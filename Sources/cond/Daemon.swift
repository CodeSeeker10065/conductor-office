import Foundation
import ConductorCore

/// The hub loop: plain code, no LLM. Runs under launchd while the laptop is awake.
///  - reaps workers that died (sleep/shutdown) and resumes them once
///  - dispatches queued tickets within the concurrency and review-WIP limits (+1 slot for jobs)
///  - honours the usage-limit pause
///  - resumes tickets whose BA replied on Jira
///  - with `auto` on, queues eligible assigned To Do tickets from Jira
final class Daemon {
    let store: Store
    var lastJira = Date.distantPast
    var lastBA = Date.distantPast
    var myAccount: String?

    init() throws { store = try Store() }

    static let envFile = Paths.root.appendingPathComponent("env.json")

    /// Save this shell's environment for the daemon (mode 600). Session-specific and Claude Code vars are dropped.
    static func saveEnv() throws {
        let drop: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_", "TERM_SESSION_ID", "SECURITYSESSIONID", "TERM", "TERM_PROGRAM",
                                 "TERM_PROGRAM_VERSION", "COLORTERM", "ITERM_SESSION_ID", "COLUMNS", "LINES"]
        let env = ProcessInfo.processInfo.environment.filter { k, _ in
            !drop.contains(k) && !k.hasPrefix("CLAUDE") && !k.hasPrefix("__CF") && !k.hasPrefix("OTEL_")
        }
        try JSONSerialization.data(withJSONObject: env).write(to: envFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envFile.path)
    }

    func log(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        if let fh = try? FileHandle(forWritingTo: Paths.daemonLog) { fh.seekToEndOfFile(); fh.write(Data(line.utf8)); try? fh.close() }
        else { try? line.write(to: Paths.daemonLog, atomically: true, encoding: .utf8) }
    }

    func run() -> Never {
        if Paths.daemonAlive { print("The hub daemon is already running."); exit(0) }
        try? String(getpid()).write(to: Paths.daemonPid, atomically: true, encoding: .utf8)
        // launchd starts us with a bare environment; workers need the user's shell environment
        // (PATH, JAVA_HOME, Android/Flutter vars …), saved by scripts/build-app.sh via `cond _saveenv`.
        if let data = try? Data(contentsOf: Self.envFile), let env = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (k, v) in env { setenv(k, v, 1) }
        }
        log("daemon started (pid \(getpid()))")
        signal(SIGTERM) { _ in try? FileManager.default.removeItem(at: Paths.daemonPid); exit(0) }
        while true {
            do { try tick() } catch { log("tick error: \(error)") }
            Thread.sleep(forTimeInterval: 15)
        }
    }

    func tick() throws {
        try reap()
        let now = Date()
        if now.timeIntervalSince(lastBA) > 300 { lastBA = now; checkBA() }
        if store.get(.auto) == "on", now.timeIntervalSince(lastJira) > 300 { lastJira = now; pollJira() }
        let pausedUntil = store.getDouble(.pausedUntil)
        if pausedUntil > now.timeIntervalSince1970 { return }
        if pausedUntil > 0 { try store.set(.pausedUntil, "0"); try store.append("hub", "ok", "Usage limit reset · dispatch resumed") }
        try dispatch()
    }

    /// Workers whose process vanished: resume once, then mark stalled.
    func reap() throws {
        for t in try store.tickets() where t.stage.isRunning && !workerLive(t) {
            if t.resumes < 1, let sid = t.sessionId, Caps.blocked(t, store: store) == nil {
                try store.setField(t.key, "resume_next", .int(1))
                try store.setStage(t.key, .queued, note: "Interrupted · will resume", event: ("wait", "Worker process vanished (sleep or shutdown?) · will resume"))
                log("\(t.key) interrupted; queued for resume (session \(sid.prefix(8)))")
            } else {
                try store.setStage(t.key, .stalled, note: "The worker process vanished",
                                   question: "The worker stopped unexpectedly. Resume it with `cond resume \(t.key)`, or look at `cond watch \(t.key)`.",
                                   event: ("alert", "Stalled · worker process vanished"))
            }
        }
    }

    /// PRs that finished review but aren't merged or closed yet (state from the office app's gh cache).
    func waitingReviews(_ all: [Ticket]) -> Int {
        let states = (try? Data(contentsOf: Paths.prStatesCache)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: Any]] } ?? [:]
        let week = Date().timeIntervalSince1970 - 7 * 86400
        return all.filter { t in
            guard t.stage == .done, !t.isJob, let pr = t.prUrl, t.updatedAt > week else { return false }
            let s = states[pr]?["state"] as? String ?? "OPEN"
            return s != "MERGED" && s != "CLOSED"
        }.count
    }

    func dispatch() throws {
        let all = try store.tickets()
        // Jobs: one express slot.
        if !all.contains(where: { $0.isJob && workerLive($0) }),
           let job = all.filter({ $0.isJob && $0.stage == .queued }).min(by: { $0.startedAt < $1.startedAt }) {
            try startWorker(store, key: job.key, event: ("info", "Started on the express desk · \(job.recipe ?? "job")"))
            log("job \(job.key) started")
        }
        let live = all.filter { !$0.isJob && workerLive($0) }.count
        var free = store.getInt(.concurrency) - live
        guard free > 0 else { return }
        let queued = all.filter { !$0.isJob && $0.stage == .queued }
            .sorted { ($0.resumeNext ? 1 : 0, $0.priority, -$0.startedAt) > ($1.resumeNext ? 1 : 0, $1.priority, -$1.startedAt) }
        let wip = waitingReviews(all), wipLimit = store.getInt(.wip)
        for t in queued where free > 0 {
            if t.resumeNext, let sid = t.sessionId {
                try startWorker(store, key: t.key, resumeSid: sid, event: ("info", "Resumed after interruption"))
            } else {
                if wip >= wipLimit {
                    try store.setNote(t.key, "Waiting: \(wip) reviewed PRs need your merge first (limit \(wipLimit))")
                    continue
                }
                try startWorker(store, key: t.key, event: ("info", "Picked up · worker started"))
                if store.get(.claimLabel) == "on", let cfg = JiraConfig.load() {
                    do { try Jira.addLabel(cfg, key: t.key, label: "claude-auto") } catch { log("claim label failed for \(t.key): \(error)") }
                }
            }
            log("dispatched \(t.key)")
            free -= 1
        }
    }

    /// Tickets waiting on the BA: resume when someone other than you comments after the question.
    func checkBA() {
        guard let cfg = JiraConfig.load(), let waiting = try? store.tickets().filter({ $0.stage == .ba }), !waiting.isEmpty else { return }
        do {
            if myAccount == nil { myAccount = try Jira.myAccountId(cfg) }
            for t in waiting {
                let replied = try Jira.latestComments(cfg, key: t.key).contains { $0.author != myAccount && $0.created > t.stageSince }
                guard replied, let sid = t.sessionId else { continue }
                try startWorker(store, key: t.key, resumeSid: sid,
                                prompt: "Message from the user (via Conductor): The BA has replied on Jira. Re-read the ticket and its comments, then continue the /dev run for \(t.key). End with the AUTO-RESULT line as before.",
                                event: ("ok", "BA replied on Jira · resuming"))
                log("\(t.key) BA replied; resumed")
            }
        } catch { log("BA check failed: \(error)") }
    }

    /// Auto pickup: queue assigned To Do tickets that have a repo mapping and aren't design work.
    func pollJira() {
        guard let cfg = JiraConfig.load() else { log("auto pickup: Jira not set up"); return }
        do {
            let issues = try Jira.search(cfg, jql: store.get(.autoJql), max: 30)
            let known = Set(try store.tickets().map(\.key))
            let prio = ["Highest": 5, "High": 4, "Medium": 3, "Low": 2, "Lowest": 1]
            for i in issues {
                guard let key = i["key"] as? String, !known.contains(key) else { continue }
                let type = (i["type"] as? String ?? "").lowercased()
                let labels = (i["labels"] as? [String] ?? []).map { $0.lowercased() }
                if type == "epic" || type.contains("design") || labels.contains(where: { $0.contains("design") || $0 == "ui" || $0 == "claude-skip" }) { continue }
                let lines = repoLines(forKey: key, overrides: [])
                if lines.isEmpty { continue }
                try store.enqueue(key: key, title: i["summary"] as? String, repo: lines.count == 1 ? (lines[0] as NSString).lastPathComponent : "\(lines.count) candidate repos",
                                  repos: lines.joined(separator: "\n"), priority: prio[i["priority"] as? String ?? ""] ?? 3,
                                  event: "Queued by auto pickup from Jira")
                log("auto-queued \(key)")
            }
        } catch { log("auto pickup failed: \(error)") }
    }
}
