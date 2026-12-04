import Foundation
import Darwin
import ConductorCore

/// Real path of this binary (Bundle.main would point at the office app when cond lives inside its bundle).
let selfPath: String = {
    var size: UInt32 = 4096
    var buf = [CChar](repeating: 0, count: Int(size))
    if _NSGetExecutablePath(&buf, &size) == 0 {
        return URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path
    }
    return CommandLine.arguments[0]
}()

func isAlive(_ pid: Int?) -> Bool { pid.map { kill(pid_t($0), 0) == 0 } ?? false }

/// A worker counts as live when its claude process is alive, or it was started in the last 90 s
/// (the supervisor hasn't recorded the pid yet).
func workerLive(_ t: Ticket) -> Bool {
    t.stage.isRunning && (isAlive(t.pid) || (t.pid == nil && Date().timeIntervalSince1970 - t.updatedAt < 90))
}

/// Start `cond <args>` in its own session so it survives the terminal closing.
func spawnDetached(_ args: [String], log: URL) throws {
    try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_adddup2(&fa, 1, 2)
    let argv: [UnsafeMutablePointer<CChar>?] = ([selfPath] + args).map { strdup($0) } + [nil]
    let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, selfPath, &fa, &attr, argv, envp)
    posix_spawn_file_actions_destroy(&fa)
    posix_spawnattr_destroy(&attr)
    if rc != 0 { throw DBError(description: "posix_spawn failed: \(String(cString: strerror(rc)))") }
}

/// Candidate repo lines for a ticket: explicit paths, else the repo map entry for its project key.
func repoLines(forKey key: String, overrides: [String]) -> [String] {
    if !overrides.isEmpty { return overrides.map { "- \(Paths.expandTilde($0))" } }
    let prefix = String(key.split(separator: "-").first ?? "")
    guard let url = Paths.repoMap, let data = try? Data(contentsOf: url),
          let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let repos = map[prefix] as? [[String: Any]] else { return [] }
    return repos.map { r in
        var line = "- \(Paths.expandTilde(r["path"] as? String ?? "?"))"
        if let d = r["desc"] as? String { line += " — \(d)" }
        if let t = r["targetBranch"] as? String { line += " — targetBranch: \(t)" }
        if let n = r["targetNote"] as? String { line += " (\(n))" }
        return line
    }
}

func writeContext(key: String, repos: [String]) throws {
    guard let overlay = try? String(contentsOf: Paths.overlay, encoding: .utf8) else {
        throw DBError(description: "missing \(Paths.overlay.path). Run scripts/build-app.sh to install it.")
    }
    let ctx = overlay + "\n\n## This run\nTicket: \(key)\nThis ticket's private worktree folder: \(Paths.worktree(key).path)\nCandidate repos:\n" + repos.joined(separator: "\n") + "\n"
    try FileManager.default.createDirectory(at: Paths.workerDir(key), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: Paths.worktree(key), withIntermediateDirectories: true)
    try ctx.write(to: Paths.context(key), atomically: true, encoding: .utf8)
}

enum Caps {
    /// nil when the ticket may run another round, else the reason it may not.
    static func blocked(_ t: Ticket, store: Store) -> String? {
        if t.rounds >= store.getInt(.maxRounds) { return "Reached the \(store.getInt(.maxRounds))-round cap for one ticket" }
        if t.cost >= store.getDouble(.maxCost) { return String(format: "Reached the $%.0f cost cap for one ticket", store.getDouble(.maxCost)) }
        return nil
    }
}

let resumePrompt = { (key: String) in
    """
    Your previous run was interrupted (the machine slept or shut down, or a usage limit stopped it). \
    Continue the /dev run for \(key) from where you stopped, following the unattended rules. \
    End with the AUTO-RESULT line as before.
    """
}

/// Start (or resume) the worker for a queued or waiting ticket. Shared by `cond run`, `cond answer` and the daemon.
func startWorker(_ store: Store, key: String, resumeSid: String? = nil, prompt: String? = nil,
                 event: (kind: String, text: String)? = nil) throws {
    guard let t = try store.ticket(key) else { throw DBError(description: "unknown ticket \(key)") }
    if let why = Caps.blocked(t, store: store) {
        try store.setStage(key, .failed, note: why, question: "\(why). Raise it with `cond config maxRounds|maxCost <n>` and `cond resume \(key)`, or look at `cond why \(key)`.",
                           event: ("alert", why))
        notify("\(key) stopped", why)
        return
    }
    if t.isJob {
        try store.setStage(key, .reading, note: "Starting the job", event: event ?? ("info", "Job started"))
        var args = ["_supervise", key]
        if let resumeSid, let prompt { args += ["--resume", resumeSid, "--prompt", prompt] }
        try spawnDetached(args, log: Paths.supervisorLog(key))
        return
    }
    if resumeSid == nil {
        let lines = (t.repos?.split(separator: "\n").map(String.init)).flatMap { $0.isEmpty ? nil : $0 } ?? repoLines(forKey: key, overrides: [])
        if lines.isEmpty { throw DBError(description: "no repos for \(key) in the repo map; queue it with --repo <path>") }
        try writeContext(key: key, repos: lines)
        try? FileManager.default.removeItem(at: Paths.stream(key))
    } else if !FileManager.default.fileExists(atPath: Paths.context(key).path) {
        try writeContext(key: key, repos: repoLines(forKey: key, overrides: []))
    }
    if resumeSid != nil { try store.setField(key, "resumes", .int(Int64(t.resumes + 1))) }
    try store.setStage(key, .reading, note: resumeSid == nil ? "Starting the worker" : "Resuming", question: nil,
                       event: event ?? ("info", resumeSid == nil ? "Worker started" : "Resumed"))
    var args = ["_supervise", key]
    if let resumeSid { args += ["--resume", resumeSid, "--prompt", prompt ?? resumePrompt(key)] }
    try spawnDetached(args, log: Paths.supervisorLog(key))
}
