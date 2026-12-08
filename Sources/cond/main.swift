import Foundation
import Darwin
import ConductorCore

// MARK: - helpers

let C = (reset: "\u{1B}[0m", dim: "\u{1B}[2m", bold: "\u{1B}[1m", red: "\u{1B}[31m", green: "\u{1B}[32m",
         yellow: "\u{1B}[33m", cyan: "\u{1B}[36m", magenta: "\u{1B}[35m")

func die(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("cond: \(msg)\n".utf8))
    exit(1)
}

func fmtAge(_ secs: Double) -> String {
    let m = Int(max(0, secs) / 60)
    return m < 60 ? "\(m)m" : "\(m / 60)h\(String(format: "%02d", m % 60))m"
}

func fmtTime(_ ts: Double) -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    return f.string(from: Date(timeIntervalSince1970: ts))
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count) }

func stageColor(_ s: Stage) -> String {
    switch s {
    case .needs, .failed, .stalled, .unclear: return C.red
    case .ba: return C.yellow
    case .done: return C.green
    case .stopped, .queued: return C.dim
    default: return C.cyan
    }
}

func eventColor(_ kind: String) -> String {
    kind == "alert" ? C.red : kind == "ok" ? C.green : kind == "wait" ? C.yellow : C.reset
}

func validKey(_ s: String) -> String? {
    let k = s.uppercased()
    return k.range(of: #"^[A-Z][A-Z0-9]+-\d+$"#, options: .regularExpression) != nil ? k : nil
}

/// Printed when `cond run` / `cond queue` get no key, `--help`, or something that isn't a key. The conductor chat
/// reads this when work has no ticket yet, so it must point at the way forward, not stop at "needs a key".
let noTicketHelp = """
No Jira ticket yet? Create it and start the worker in one step:
  cond new --project KEY --type Story|Task|Bug --title "…" [--priority Medium] [--relates KEY]... \\
           [--run|--queue] [--repo PATH]... --description-file - <<'EOF'
  <ticket description in Markdown>
  EOF
  (--description "text" or --description-file PATH also work)
  (only after the user said yes or asked you to start the work; format the text with the jira-* template skill)
"""

/// Parse `KEY... [--repo P]... [--title T] [--priority N]`.
func parseTicketArgs(_ args: [String]) -> (keys: [String], repos: [String], title: String?, priority: Int) {
    var keys: [String] = [], repos: [String] = [], title: String?, priority = 0
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--repo": i += 1; if i < args.count { repos.append(args[i]) }
        case "--title": i += 1; if i < args.count { title = args[i] }
        case "--priority": i += 1; if i < args.count { priority = Int(args[i]) ?? 0 }
        case "-h", "--help", "help":
            print("usage: cond run <JIRA-KEY> [--repo PATH]... [--title TEXT]\n       cond queue <KEY>... [--priority N] [--repo PATH]\n\n" + noTicketHelp)
            exit(0)
        default:
            guard let k = validKey(args[i]) else { die("'\(args[i])' is not a Jira key.\n\n" + noTicketHelp) }
            keys.append(k)
        }
        i += 1
    }
    return (keys, repos, title, priority)
}

func enqueueTickets(_ store: Store, _ keys: [String], repos: [String], title: String?, priority: Int, event: String) throws {
    for key in keys {
        if let t = try store.ticket(key), workerLive(t) { die("\(key) already has a running worker. See `cond watch \(key)`.") }
        let lines = repoLines(forKey: key, overrides: repos)
        if lines.isEmpty { die("no repos for project \(key.split(separator: "-")[0]) in the repo map. Pass --repo <path>.") }
        try store.enqueue(key: key, title: title, repo: lines.count == 1 ? (lines[0] as NSString).lastPathComponent : "\(lines.count) candidate repos",
                          repos: lines.joined(separator: "\n"), priority: priority, event: event)
    }
}

// MARK: - commands

func cmdRun(_ args: [String]) throws {
    let p = parseTicketArgs(args)
    guard let key = p.keys.first, p.keys.count == 1 else { die("usage: cond run <JIRA-KEY> [--repo PATH]... [--title TEXT]\n\n" + noTicketHelp) }
    let store = try Store()
    try enqueueTickets(store, [key], repos: p.repos, title: p.title, priority: 9, event: "Started by you")
    try startWorker(store, key: key)
    print("\(C.green)●\(C.reset) Started \(C.bold)\(key)\(C.reset) now (skips the queue).")
    print("  Live feed: cond watch \(key)   ·   Timeline: cond why \(key)   ·   Office: cond office")
}

/// `cond new`: create a Jira ticket for work that has none (assigned to the user, moved to To Do, linked), then
/// optionally start or queue its worker. The conductor runs this only after the user asked for the ticket.
func cmdNew(_ args: [String]) throws {
    var project: String?, type = "Task", title: String?, desc: String?, priority: String?, relates: [String] = []
    var repos: [String] = [], labels: [String] = [], start: String? = nil
    var i = 0
    func val() -> String { i += 1; guard i < args.count else { die("\(args[i - 1]) needs a value") }; return args[i] }
    while i < args.count {
        switch args[i] {
        case "--project": project = val().uppercased()
        case "--type": type = val()
        case "--title", "--summary": title = val()
        case "--description": desc = val()
        case "--description-file":
            let f = val()
            if f == "-" || f == "/dev/stdin" { desc = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self); break }
            guard let t = try? String(contentsOfFile: Paths.expandTilde(f), encoding: .utf8) else { die("can't read \(f)") }
            desc = t
        case "--priority": priority = val()
        case "--relates", "--link":
            let k = val(); guard let v = validKey(k) else { die("'\(k)' is not a Jira key") }; relates.append(v)
        case "--label": labels.append(val())
        case "--repo": repos.append(val())
        case "--run": start = "run"
        case "--queue": start = "queue"
        case "-h", "--help", "help": print(noTicketHelp); exit(0)
        default: die("unknown option \(args[i])\n\n" + noTicketHelp)
        }
        i += 1
    }
    guard let project, project.range(of: #"^[A-Z][A-Z0-9]+$"#, options: .regularExpression) != nil else { die("--project KEY is required\n\n" + noTicketHelp) }
    guard let title, !title.isEmpty else { die("--title is required") }
    guard let desc, !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { die("--description or --description-file is required") }
    guard let cfg = JiraConfig.load() else { die("Jira not set up. Run `cond setup` (or open the office → Setup).") }
    // Check repos before touching Jira, so a bad --repo doesn't leave an orphan ticket.
    if start != nil, repoLines(forKey: "\(project)-0", overrides: repos).isEmpty {
        die("no repos for project \(project) in the repo map. Pass --repo <path>.")
    }

    let key = try Jira.createIssue(cfg, project: project, type: type, summary: title, description: desc,
                                   priority: priority, labels: labels)
    let url = cfg.site + "/browse/" + key
    print("\(C.green)●\(C.reset) Created \(C.bold)\(key)\(C.reset) (\(type)) · assigned to you · \(url)")
    do { if try !Jira.transition(cfg, key: key, to: "To Do") { print("  status: left as created (no transition to To Do)") } }
    catch { print("  \(C.yellow)couldn't move it to To Do: \(error)\(C.reset)") }
    for r in relates {
        do { try Jira.link(cfg, key, relatesTo: r); print("  linked: relates to \(r)") }
        catch { print("  \(C.yellow)couldn't link \(r): \(error)\(C.reset)") }
    }

    guard let start else { print("  Start it: cond run \(key)\(repos.map { " --repo \($0)" }.joined())"); return }
    let store = try Store()
    if start == "run" {
        try enqueueTickets(store, [key], repos: repos, title: title, priority: 9, event: "Created and started by you")
        try startWorker(store, key: key)
        print("\(C.green)●\(C.reset) Started \(C.bold)\(key)\(C.reset) now. Live feed: cond watch \(key)")
    } else {
        try enqueueTickets(store, [key], repos: repos, title: title, priority: 0, event: "Created and queued by you")
        print("\(C.green)●\(C.reset) Queued \(key).")
    }
}

func cmdQueue(_ args: [String]) throws {
    let p = parseTicketArgs(args)
    if p.keys.isEmpty { die("usage: cond queue <KEY>... [--priority N] [--repo PATH]\n\n" + noTicketHelp) }
    let store = try Store()
    try enqueueTickets(store, p.keys, repos: p.repos, title: p.title, priority: p.priority, event: "Queued by you")
    print("\(C.green)●\(C.reset) Queued \(p.keys.joined(separator: ", ")).")
    if !Paths.daemonAlive { print("\(C.yellow)The hub daemon isn't running, so nothing will start. Run scripts/build-app.sh or `cond run <KEY>`.\(C.reset)") }
}

func cmdUnqueue(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key) else { die("unknown ticket \(key)") }
    guard t.stage == .queued else { die("\(key) is \(t.stage.rawValue), not queued") }
    try store.setStage(key, .stopped, note: "Removed from the queue", event: ("info", "Removed from the queue by you"))
    print("Removed \(key) from the queue.")
}

func cmdPrioritize(_ key: String, _ n: Int) throws {
    let store = try Store()
    guard try store.ticket(key) != nil else { die("unknown ticket \(key)") }
    try store.setField(key, "priority", .int(Int64(n)))
    try store.append(key, "info", "Priority set to \(n)")
    print("\(key) priority = \(n). Higher runs first.")
}

func cmdSupervise(_ args: [String]) throws {
    guard let key = args.first else { die("_supervise needs a key") }
    var resume: String?; var prompt = "\(Skills.slash(.dev)) \(key)"
    var i = 1
    while i < args.count {
        if args[i] == "--resume", i + 1 < args.count { resume = args[i + 1]; i += 1 }
        else if args[i] == "--prompt", i + 1 < args.count { prompt = args[i + 1]; i += 1 }
        i += 1
    }
    let code = try Supervisor(key: key, resumeSid: resume, prompt: prompt).run()
    exit(code)
}

func cmdAnswer(_ key: String, _ text: String, eventText: String = "You answered · resuming the same session") throws {
    let store = try Store()
    guard let t = try store.ticket(key) else { die("unknown ticket \(key)") }
    if workerLive(t) { die("\(key) is still running. Answer once it stops and asks.") }
    guard let sid = t.sessionId else { die("\(key) has no session to resume. Start it again with `cond run \(key)`.") }
    let prompt = """
    Message from the user (via Conductor): \(text)

    Continue the \(t.isJob ? "job" : "\(Skills.slash(.dev)) run for \(key)") from where you stopped, following the rules you were given. \
    End with the AUTO-RESULT line as before.
    """
    try startWorker(store, key: key, resumeSid: sid, prompt: prompt, event: ("ok", eventText))
    print("\(C.green)●\(C.reset) Resumed \(key). Live feed: cond watch \(key)")
}

func cmdStop(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key) else { die("unknown ticket \(key)") }
    try store.setStage(key, .stopped, note: "Stopped by you", event: ("info", "Stopped by you"))
    if let pid = t.pid, isAlive(pid) { kill(pid_t(pid), SIGTERM) }
    print("Stopped \(key).")
}

func hubLine(_ store: Store) -> String {
    let paused = store.getDouble(.pausedUntil)
    var parts = [Paths.daemonAlive ? "\(C.green)hub running\(C.reset)" : "\(C.red)hub not running\(C.reset)",
                 "auto pickup \(store.get(.auto))", "\(store.get(.concurrency)) workers max"]
    if paused > Date().timeIntervalSince1970 { parts.append("\(C.yellow)paused (usage limit) until \(fmtTime(paused))\(C.reset)") }
    return parts.joined(separator: " · ")
}

func cmdStatus() throws {
    let store = try Store()
    let now = Date().timeIntervalSince1970
    print(hubLine(store))
    let tickets = try store.tickets().filter { !$0.archived && $0.stage != .stopped && ($0.stage != .done || now - $0.updatedAt < 86400) }
    if tickets.isEmpty { print("\nNothing on the floor. Start one with `cond run <KEY>` or `cond queue <KEY>`."); return }
    print("\n\(C.bold)\(pad("TICKET", 13)) \(pad("STAGE", 9)) \(pad("TIME", 7)) NOTE\(C.reset)")
    for t in tickets {
        let end = t.stage.isRunning ? now : t.updatedAt
        var stage = t.stage.rawValue
        if t.stage.isRunning && !workerLive(t) { stage += "?" }
        let name = t.isJob ? "\(t.key)" : t.key
        print("\(pad(name, 13)) \(stageColor(t.stage))\(pad(stage, 9))\(C.reset) \(pad(fmtAge(end - t.startedAt), 7)) \(StreamParser.oneLine(t.note ?? "", 70))")
    }
    for t in tickets where (t.stage.isWaitingOnYou || t.stage == .ba) && !(t.question ?? "").isEmpty {
        print("\n\(stageColor(t.stage))\(t.key) · \(t.stage.rawValue)\(C.reset)\n\(StreamParser.oneLine(t.question ?? "", 400))")
        print(t.stage == .ba ? "\(C.dim)When the BA replies it resumes by itself (or: cond resume \(t.key))\(C.reset)"
                             : "\(C.dim)Answer: cond answer \(t.key) \"…\"\(C.reset)")
    }
}

func cmdWhy(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key) else { die("unknown ticket \(key)") }
    print("\(C.bold)\(t.key)\(C.reset) · \(t.title ?? "")\(t.isJob ? " · job: \(t.recipe ?? "")" : "")")
    print("Stage: \(stageColor(t.stage))\(t.stage.rawValue)\(C.reset) · rounds \(t.rounds) · \(t.tokens / 1000)k tokens · $\(String(format: "%.2f", t.cost)) · priority \(t.priority)")
    if let pr = t.prUrl { print("PR: \(pr)") }
    if let s = t.sessionId { print("Session: \(s)  (cond open \(key) to talk to it, cond ask \(key) \"…\" for a quick question)") }
    print("")
    for e in try store.events(key: key, limit: 200) {
        print("\(C.dim)\(fmtTime(e.ts))\(C.reset)  \(eventColor(e.kind))\(e.text)\(C.reset)")
    }
    if let q = t.question, !q.isEmpty { print("\n\(stageColor(t.stage))Open question:\(C.reset)\n\(q)") }
}

func cmdLog(_ n: Int) throws {
    for e in try Store().events(limit: n) {
        print("\(C.dim)\(fmtTime(e.ts))\(C.reset)  \(pad(e.key, 12)) \(eventColor(e.kind))\(e.text)\(C.reset)")
    }
}

func cmdWatch(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key) else { die("unknown ticket \(key)") }
    print("\(C.bold)\(key)\(C.reset) · \(t.title ?? "") \(C.dim)(read-only live feed · Ctrl-C to close; the worker keeps running)\(C.reset)\n")
    let url = Paths.stream(key)
    var waited = 0
    while !FileManager.default.fileExists(atPath: url.path) {
        if waited > 120 { die("no stream yet at \(url.path) (is it still queued? see cond status)") }
        Thread.sleep(forTimeInterval: 0.5); waited += 1
    }
    let fh = try FileHandle(forReadingFrom: url)
    var buffer = Data()
    var names: [String: String] = [:]
    var idleTicks = 0
    while true {
        let chunk = fh.readData(ofLength: 1 << 16)
        if chunk.isEmpty {
            idleTicks += 1
            if idleTicks % 4 == 0, let cur = try store.ticket(key), !workerLive(cur) {
                print("\n\(stageColor(cur.stage))■ Worker stopped · \(cur.stage.rawValue)\(C.reset) \(StreamParser.oneLine(cur.note ?? "", 120))")
                if let q = cur.question, !q.isEmpty, cur.stage != .done { print("\n\(q)") }
                return
            }
            Thread.sleep(forTimeInterval: 0.5)
            continue
        }
        idleTicks = 0
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            for item in StreamParser.parse(line) {
                switch item {
                case .session(let sid): print("\(C.dim)● session \(sid.prefix(8))…\(C.reset)")
                case .text(let s): print("\n" + s.trimmingCharacters(in: .whitespacesAndNewlines))
                case .toolUse(let id, let name, let input):
                    names[id] = name
                    print("\(C.cyan)→ \(StreamParser.describe(name: name, input: input))\(C.reset)")
                case .toolResult(let id, let text, let isError):
                    if isError { print("\(C.red)  ✗ \(names[id] ?? ""): \(StreamParser.oneLine(text, 220))\(C.reset)") }
                case .result(_, _, let cost, _, let isError):
                    print("\n\(isError ? C.red : C.green)■ round finished · $\(String(format: "%.2f", cost))\(C.reset)")
                }
            }
        }
    }
}

func cmdOpen(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key), let sid = t.sessionId else { die("\(key) has no session yet") }
    if workerLive(t) {
        print("\(C.yellow)\(key) is still running; opening the live feed instead.\(C.reset)")
        try cmdWatch(key); return
    }
    let dir = t.isJob ? (t.repo.map(Paths.expandTilde) ?? Paths.workerDir(key).path) : Paths.worktree(key).path
    chdir(FileManager.default.fileExists(atPath: dir) ? dir : Paths.workerDir(key).path)
    let argv: [UnsafeMutablePointer<CChar>?] = ["claude", "--resume", sid].map { strdup($0) } + [nil]
    execvp("claude", argv)
    die("could not exec claude: \(String(cString: strerror(errno)))")
}

/// Ask a stopped worker a question without changing its session (forked, read-only).
func cmdAsk(_ key: String, _ question: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key), let sid = t.sessionId else { die("\(key) has no session yet") }
    if workerLive(t) { die("\(key) is still running. Use `cond watch \(key)`, or ask once it stops.") }
    let dir = t.isJob ? (t.repo.map(Paths.expandTilde) ?? Paths.workerDir(key).path) : Paths.worktree(key).path
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["claude", "-p", "Question from the user about this work (answer briefly, from what you did; change nothing): \(question)",
                   "--resume", sid, "--fork-session", "--permission-mode", "dontAsk",
                   "--allowedTools", "Read", "Grep", "Glob", "Bash(git log:*)", "Bash(git diff:*)", "Bash(git show:*)",
                   "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, "--output-format", "text"]
    p.currentDirectoryURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: dir) ? dir : Paths.workerDir(key).path)
    try p.run(); p.waitUntilExit()
}

func cmdJob(_ args: [String]) throws {
    guard let name = args.first, let recipe = Recipe.all[name] else {
        print("usage: cond job <recipe> \"what to do / link / pasted text\" [--repo PATH]\n\nRecipes:")
        for r in Recipe.all.values.sorted(by: { $0.name < $1.name }) {
            print("  \(pad(r.name, 13)) \(r.label)\(r.needsRepo ? "  (pass --repo for the code it should read)" : "")")
        }
        print("\nFor logs, put the confirmed project, environment and time range in the text.")
        exit(args.isEmpty ? 0 : 1)
    }
    var repo: String?; var words: [String] = []; var wait = false; var timeout = 540
    var i = 1
    while i < args.count {
        if args[i] == "--repo", i + 1 < args.count { repo = Paths.expandTilde(args[i + 1]); i += 1 }
        else if args[i] == "--wait" { wait = true }
        else if args[i] == "--timeout", i + 1 < args.count { timeout = Int(args[i + 1]) ?? timeout; i += 1 }
        else { words.append(args[i]) }
        i += 1
    }
    var input = words.joined(separator: " ")
    if input.isEmpty || input == "-" { input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
    if input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { die("give the job some input (text, a link, or pipe it in)") }
    if recipe.name == "review-pr" {
        if !Recipe.isPrURL(input) { die("review-pr needs a PR/MR link (https://github.com/…/pull/N or https://…/-/merge_requests/N)") }
        // Run inside the local clone when we have one: /pr-review then fetches into a worktree instead of cloning.
        if repo == nil, let local = localRepo(forPrIn: input) { repo = local }
    }
    if recipe.needsRepo && repo == nil { print("\(C.yellow)Tip: pass --repo <path> so it can read the code.\(C.reset)") }
    let store = try Store()
    let key = try store.nextJobKey()
    try FileManager.default.createDirectory(at: Paths.workerDir(key), withIntermediateDirectories: true)
    try input.write(to: Paths.jobInput(key), atomically: true, encoding: .utf8)
    // Started from a conductor chat (office or Terminal): remember it so "Discuss in chat" continues there.
    if let sid = ProcessInfo.processInfo.environment["CLAUDE_CODE_SESSION_ID"], !sid.isEmpty {
        try? sid.write(to: Paths.originThread(key), atomically: true, encoding: .utf8)
    }
    try store.enqueue(key: key, title: "\(recipe.label): \(StreamParser.oneLine(input, 60))", repo: repo, kind: "job",
                      recipe: recipe.name, event: "New job · \(recipe.name)")
    print("\(C.green)●\(C.reset) \(key) queued (\(recipe.label)). The report lands in `cond inbox`.")
    if recipe.name == "review-pr" {
        let posts = !input.contains("--dry-run")
        print("  Runs \(Skills.slash(.review)) \(Recipe.prArgs(input))\(repo.map { " in \($0)" } ?? "")")
        print("  " + (posts ? "Posts one review comment on the PR. It never approves or merges." : "Dry run: nothing is posted."))
    }
    if !Paths.daemonAlive {
        try startWorker(store, key: key)
        print("  (hub daemon not running, so it started right away)")
    }
    if wait { try cmdWait([key, "--timeout", String(timeout)]) }
}

/// Block until a job (or ticket worker) stops, then print its report. Gives up after --timeout seconds (default 540,
/// under the Bash tool's 10-minute cap) and says so; call it again to keep waiting.
func cmdWait(_ args: [String]) throws {
    guard let key = args.first?.uppercased() else { die("usage: cond wait JOB-n [--timeout SECONDS]") }
    var timeout = 540
    if let t = args.firstIndex(of: "--timeout"), t + 1 < args.count { timeout = Int(args[t + 1]) ?? timeout }
    let store = try Store()
    guard try store.ticket(key) != nil else { die("no job or ticket \(key)") }
    let start = Date()
    while true {
        guard let t = try store.ticket(key) else { die("\(key) disappeared") }
        if t.stage != .queued && !t.stage.isRunning {
            if t.isJob, FileManager.default.fileExists(atPath: Paths.report(key).path) { try cmdReport(key); return }
            print("\(key) stopped: \(t.stage.rawValue)\(t.question.map { " · question: \($0)" } ?? "")\(t.note.map { " · \($0)" } ?? "")")
            return
        }
        if Date().timeIntervalSince(start) >= Double(timeout) {
            print("\(key) is still \(t.stage.rawValue) after \(Int(Date().timeIntervalSince(start)))s. Run `cond wait \(key)` again to keep waiting.")
            return
        }
        Thread.sleep(forTimeInterval: 3)
    }
}

/// The local clone (from the repo map) whose origin is the PR's repo, if any.
func localRepo(forPrIn input: String) -> String? {
    let r = NSRange(input.startIndex..., in: input)
    guard let m = Recipe.prURLRe.firstMatch(in: input, range: r), let rr = Range(m.range, in: input),
          let slug = Recipe.prSlug(String(input[rr])),
          let url = Paths.repoMap, let data = try? Data(contentsOf: url),
          let map = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let paths = Set(map.values.compactMap { $0 as? [[String: Any]] }.flatMap { $0 }.compactMap { $0["path"] as? String }.map(Paths.expandTilde))
    for path in paths.sorted() where FileManager.default.fileExists(atPath: path + "/.git") {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", path, "remote", "get-url", "origin"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { continue }
        let origin = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // git@host:owner/repo.git or https://host/owner/repo(.git)
        var norm = origin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: ":", with: "/")
        if norm.hasSuffix(".git") { norm.removeLast(4) }
        if norm.hasSuffix("/" + slug) { return path }
    }
    return nil
}

/// `cond review <PR link> [TICKET] [--dry-run] [--jira] [--repo PATH]` = `cond job review-pr …` (runs /pr-review).
func cmdReview(_ args: [String]) throws {
    if args.isEmpty { die("usage: cond review <PR/MR link> [TICKET] [--dry-run] [--jira] [--repo PATH]") }
    try cmdJob(["review-pr"] + args)
}

/// `cond maint` — the technician in the office. Edits are recorded by a Claude Code hook (`cond _maint-hook`).
func cmdMaint(_ args: [String]) throws {
    var what: String?
    var rest: [String] = []
    var i = 0
    while i < args.count {
        if args[i] == "--what", i + 1 < args.count { what = args[i + 1]; i += 1 } else { rest.append(args[i]) }
        i += 1
    }
    switch rest.first ?? "status" {
    case "on":
        let label = what ?? (rest.count > 1 ? rest.dropFirst().joined(separator: " ") : "Working on the hub")
        if Maintenance.touch("hub", what: label, manual: true) { try? Store().append("hub", "info", "Technician arrived · \(label)") }
        print("Technician is in and stays until `cond maint off` (or 30 min without changes).")
    case "off":
        Maintenance.stop()
        print("Technician is packing up.")
    case "touch":
        guard rest.count > 1 else { die("usage: cond maint touch <file|label> [--what TEXT]") }
        if Maintenance.touch(rest[1], what: what, manual: false) {
            try? Store().append("hub", "info", "Technician arrived · \(what ?? "editing \(rest[1])")")
        }
    default:
        if let m = Maintenance.current() {
            print("Technician working · \(m["what"] as? String ?? "") · \(m["changes"] as? Int ?? 0) change\((m["changes"] as? Int ?? 0) == 1 ? "" : "s") since \(fmtTime(m["since"] as? Double ?? 0))")
            print("Leaves around \(fmtTime(m["leavesAt"] as? Double ?? 0)) unless more changes come in.")
        } else { print("No maintenance going on.") }
    }
}

/// Claude Code PostToolUse hook: when an edit lands in the hub's source or config, record it. Silent, never fails.
func maintHook() -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let input = obj["tool_input"] as? [String: Any],
       let path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String),
       Maintenance.isHubFile(path) {
        if Maintenance.touch(path, manual: nil) {
            try? Store().append("hub", "info", "Technician arrived · someone is editing \((path as NSString).lastPathComponent)")
        }
    }
    exit(0)
}

/// Claude Code PreToolUse hook for the conductor: Artifact calls may only read. Exit 2 blocks, stderr goes to the model.
/// Anything it can't parse is blocked too (fail closed).
func artifactGuardHook() -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let name = obj["tool_name"] as? String else {
        FileHandle.standardError.write(Data("Blocked: the conductor's artifact guard couldn't read this call.\n".utf8))
        exit(2)
    }
    if let why = ArtifactGuard.check(toolName: name, input: obj["tool_input"] as? [String: Any] ?? [:]) {
        FileHandle.standardError.write(Data((why + "\n").utf8))
        exit(2)
    }
    exit(0)
}

/// `cond releases`                    latest releases per repo (tags vX.Y.Z+N[-web][-stag] only)
/// `cond releases v1.10.0+139-web-stag` a release's note and tickets (tag match), else
/// `cond releases "text"|KEY`           which releases mention it
/// Filters anywhere: --prod / --stag, --web / --app, --repo NAME. `--refresh` refetches.
func cmdReleases(_ args: [String]) throws {
    let force = args.contains("--refresh")
    var words: [String] = [], filters: [String] = [], repo: String?
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--repo", i + 1 < args.count { repo = args[i + 1].lowercased(); i += 2; continue }
        if ["--prod", "--stag", "--web", "--app"].contains(a) { filters.append(a) } else if a != "--refresh" { words.append(a) }
        i += 1
    }
    var r = Releases.load()
    if force || Releases.age(r) > Releases.maxAge {
        print("\(C.dim)Reading GitHub/GitLab releases…\(C.reset)")
        do { r = try Releases.refresh(JiraConfig.load()) }
        catch { if r == nil { throw error }; print("\(C.yellow)Couldn't refresh (\(error)); showing the cached releases.\(C.reset)") }
    }
    var all = Releases.releases(r!)
    if let repo { all = all.filter { $0.repo.lowercased().contains(repo) } }
    if filters.contains("--prod") { all = all.filter { !$0.stag } }
    if filters.contains("--stag") { all = all.filter { $0.stag } }
    if filters.contains("--web") { all = all.filter { $0.web } }
    if filters.contains("--app") { all = all.filter { !$0.web } }
    let tix = r!["tickets"] as? [String: [String: Any]] ?? [:]
    let fetched = (r!["fetchedAt"] as? Double).map { "fetched \(fmtAge(Date().timeIntervalSince1970 - $0)) ago" } ?? ""
    let q = words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
    if q.isEmpty {
        for (name, rs) in Dictionary(grouping: all, by: { $0.repo }).sorted(by: { $0.key < $1.key }) {
            print("\(C.bold)\(name)\(C.reset) · \(rs.count) releases")
            for x in rs.prefix(4) { print("  \(pad(x.tag, 24)) \(x.stag ? C.yellow : C.green)\(pad(x.flavor, 18))\(C.reset) \(x.day)  \(x.keys.count) tickets") }
        }
        if let sk = r!["skipped"] as? [[String: Any]], !sk.isEmpty {
            print("\(C.dim)Couldn't read: \(sk.map { "\($0["name"] ?? "") (\($0["reason"] ?? ""))" }.joined(separator: ", "))\(C.reset)")
        }
        print("\(C.dim)\(fetched) · `cond releases \"text\"` to search, `cond releases <tag>` for a release note\(C.reset)")
        return
    }
    let ql = q.lowercased()
    let exact = all.filter { $0.tag.lowercased() == ql || "\($0.repo) \($0.tag)".lowercased() == ql }
    if !exact.isEmpty { for x in exact { print(Releases.note(r!, x)) }; print("\(C.dim)\(fetched)\(C.reset)"); return }
    let terms = ql.split(separator: " ").map(String.init)
    func hay(_ x: Release) -> String {
        ([x.repo, x.tag, x.body] + x.keys.map { tix[$0]?["summary"] as? String ?? "" }).joined(separator: " ").lowercased()
    }
    let hits = all.filter { x in let h = hay(x); return terms.allSatisfy { h.contains($0) } }
    if hits.isEmpty { print("No release mentions \"\(q)\". \(C.dim)(\(fetched); only tags like vX.Y.Z+N[-web][-stag] are read)\(C.reset)"); return }
    print("\(C.bold)Releases\(C.reset) · \(hits.count) (newest first)")
    for x in hits.prefix(25) {
        print("  \(Releases.label(x))")
        let lines = x.body.split(separator: "\n").map(String.init).filter { l in terms.allSatisfy { l.lowercased().contains($0) } }
        for l in lines.prefix(3) { print("    \(C.dim)\(StreamParser.oneLine(l.trimmingCharacters(in: CharacterSet(charactersIn: "-* ")), 90))\(C.reset)") }
        if lines.isEmpty {   // matched through a ticket's Jira title
            for k in x.keys where terms.allSatisfy({ (tix[k]?["summary"] as? String ?? "").lowercased().contains($0) || k.lowercased().contains($0) }) {
                print("    \(C.dim)\(k) \(StreamParser.oneLine(tix[k]?["summary"] as? String ?? "", 80))\(C.reset)")
            }
        }
    }
    if hits.count > 25 { print("  \(C.dim)… \(hits.count - 25) more; narrow it (--prod, --repo NAME)\(C.reset)") }
    print("\(C.dim)\(fetched)\(C.reset)")
}

typealias Release = Releases.Release

/// `cond inbox`                                   finished jobs (newest first)
/// `cond inbox archived`                          what's been filed away
/// `cond inbox read|unread|archive|restore KEY…`  manage them; `read all`, `archive read`, `archive all`
func cmdInbox(_ args: [String] = []) throws {
    let store = try Store()
    let done = try store.tickets().filter { $0.isJob && $0.stage == .done }.sorted { $0.updatedAt > $1.updatedAt }
    let live = done.filter { !$0.archived }, filed = done.filter { $0.archived }
    func list(_ jobs: [Ticket], _ empty: String) {
        if jobs.isEmpty { print(empty); return }
        for j in jobs.prefix(30) {
            print("\(j.unread ? "\(C.cyan)●" : " ")\(C.reset) \(pad(j.key, 8)) \(C.dim)\(fmtTime(j.updatedAt))\(C.reset) \(StreamParser.oneLine(j.title ?? "", 60))\n           \(C.dim)\(StreamParser.oneLine(j.note ?? "", 100))\(C.reset)")
        }
        if jobs.count > 30 { print("  \(C.dim)… \(jobs.count - 30) older\(C.reset)") }
    }
    guard let verb = args.first?.lowercased() else {
        list(live, "Inbox is empty.")
        print("\n\(live.filter { $0.unread }.count) unread · \(filed.count) archived. Read one: cond report <JOB-n> · manage: cond inbox read|unread|archive|restore <JOB-n>…")
        return
    }
    if verb == "archived" { list(filed, "Nothing archived."); return }
    let rest = args.dropFirst().map { $0.uppercased() }
    var keys: [String]
    switch rest.first {
    case "ALL": keys = (verb == "restore" ? filed : live).map(\.key)
    case "READ" where verb == "archive": keys = live.filter { !$0.unread }.map(\.key)
    default:
        keys = rest
        let known = Set(done.map(\.key))
        if let bad = keys.first(where: { !known.contains($0) }) { die("\(bad) isn't a finished job (see cond inbox)") }
    }
    guard !keys.isEmpty else { die("say which: cond inbox \(verb) <JOB-n>… (or all\(verb == "archive" ? " / read" : ""))") }
    let n: Int
    switch verb {
    case "read": n = try store.setInbox(keys, unread: false)
    case "unread": n = try store.setInbox(keys, unread: true)
    case "archive": n = try store.setInbox(keys, archived: true)
    case "restore", "unarchive": n = try store.setInbox(keys, archived: false)
    default: die("unknown: cond inbox \(verb). Use read, unread, archive, restore or archived.")
    }
    print("\(C.green)●\(C.reset) \(verb == "restore" || verb == "unarchive" ? "Restored" : verb == "archive" ? "Archived" : "Marked \(verb)") \(keys.count) job\(keys.count == 1 ? "" : "s")\(n == 0 ? " (nothing changed)" : "").")
}

func cmdReport(_ key: String) throws {
    let store = try Store()
    guard let t = try store.ticket(key), t.isJob else { die("\(key) is not a job") }
    guard let text = try? String(contentsOf: Paths.report(key), encoding: .utf8) else { die("\(key) has no report yet (\(t.stage.rawValue))") }
    print("\(C.bold)\(key)\(C.reset) · \(t.title ?? "")\n")
    if let short = ReportSummary.load(key) { print("\(C.bold)In short\(C.reset)\n\(short)\n\n\(C.bold)Full report\(C.reset)\n") }
    print(text)
    try store.setInbox([key], unread: false)
}

func cmdNote(_ args: [String]) throws {
    let store = try Store()
    if args.first == "done", args.count > 1, let id = Int(args[1]) {
        print(try store.doneNote(id) ? "Note \(id) done." : "No open note \(id).")
        return
    }
    let text = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty {
        let notes = try store.notes()
        if notes.isEmpty { print("No notes. Add one: cond note \"text\"") }
        for n in notes { print("\(pad(String(n.id), 4)) \(C.dim)\(fmtTime(n.ts))\(C.reset) \(n.text)") }
        return
    }
    try store.addNote(text)
    try store.append("note", "info", "Note saved: \(StreamParser.oneLine(text, 80))")
    print("Saved. It shows in tomorrow's brief.")
}

func cmdConfig(_ args: [String]) throws {
    let store = try Store()
    if args.isEmpty {
        for s in Setting.allCases where s != .jobSeq {
            print("\(pad(s.rawValue, 12)) \(C.bold)\(store.get(s))\(C.reset)\n             \(C.dim)\(s.help)\(C.reset)")
        }
        return
    }
    guard let s = Setting(rawValue: args[0]) else { die("unknown setting \(args[0]). See `cond config`.") }
    guard args.count > 1 else { print(store.get(s)); return }
    let v = args.dropFirst().joined(separator: " ")
    try store.set(s, v)
    try store.append("hub", "info", "Setting \(s.rawValue) = \(StreamParser.oneLine(v, 60))")
    // A settings change is a small hub fix: the technician pops in for a few minutes.
    if s != .pausedUntil { Maintenance.touch("config", what: "Changing \(s.rawValue)") }
    print("\(s.rawValue) = \(v)")
}

func cmdBrief() throws {
    let store = try Store()
    let now = Date().timeIntervalSince1970
    let f = DateFormatter(); f.dateFormat = "EEEE d MMMM"
    print("\(C.bold)Morning brief · \(f.string(from: Date()))\(C.reset)")
    print(hubLine(store))

    // Calendar (written by the office app from macOS Calendar).
    print("\n\(C.bold)Today's meetings\(C.reset)")
    if let data = try? Data(contentsOf: Paths.calendarCache),
       let cal = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let events = cal["events"] as? [[String: Any]] {
        let sod = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let today = events.filter { ($0["start"] as? Double ?? 0) < sod + 86400 && !($0["allDay"] as? Bool ?? false) }
        if today.isEmpty { print("  No meetings today.") }
        for e in today {
            let s = e["start"] as? Double ?? 0, en = e["end"] as? Double ?? 0
            let mark = en < now ? C.dim : (s <= now ? C.cyan : C.reset)
            print("  \(mark)\(fmtTime(s))–\(fmtTime(en))  \(e["title"] as? String ?? "")\(C.reset)")
        }
    } else { print("  (open the office app once so it can read your calendar)") }

    let all = try store.tickets()
    let waiting = all.filter { ($0.stage.isWaitingOnYou || $0.stage == .ba) }
    print("\n\(C.bold)Waiting on you\(C.reset)")
    if waiting.isEmpty { print("  Nothing.") }
    for t in waiting {
        print("  \(stageColor(t.stage))\(pad(t.key, 12)) \(t.stage.rawValue)\(C.reset)  \(StreamParser.oneLine(t.question ?? t.note ?? "", 110))")
    }

    let floor = all.filter { workerLive($0) || $0.stage == .queued }
    print("\n\(C.bold)On the floor\(C.reset)")
    if floor.isEmpty { print("  Nobody working.") }
    for t in floor { print("  \(pad(t.key, 12)) \(stageColor(t.stage))\(pad(t.stage.rawValue, 9))\(C.reset) \(StreamParser.oneLine(t.note ?? "", 80))") }

    let states = (try? Data(contentsOf: Paths.prStatesCache)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String: Any]] } ?? [:]
    let ready = all.filter { t in
        guard t.stage == .done, let pr = t.prUrl, now - t.updatedAt < 7 * 86400 else { return false }
        let s = states[pr]?["state"] as? String ?? "OPEN"; return s != "MERGED" && s != "CLOSED"
    }
    print("\n\(C.bold)Ready for your review/merge\(C.reset)")
    if ready.isEmpty { print("  None.") }
    for t in ready { print("  \(pad(t.key, 12)) \(t.prUrl ?? "")  \(C.dim)\(StreamParser.oneLine(t.title ?? "", 50))\(C.reset)") }

    print("\n\(C.bold)Jira (assigned to you, not done)\(C.reset)")
    if let cfg = JiraConfig.load() {
        do {
            let issues = try Jira.search(cfg)
            let known = Dictionary(all.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            for i in issues.prefix(15) {
                let key = i["key"] as? String ?? ""
                let w = known[key].map { " \(stageColor($0.stage))[\($0.stage.rawValue)]\(C.reset)" } ?? ""
                print("  \(pad(key, 12)) \(pad(i["status"] as? String ?? "", 14)) \(StreamParser.oneLine(i["summary"] as? String ?? "", 60))\(w)")
            }
        } catch { print("  couldn't reach Jira: \(error)") }
    } else { print("  Not set up (cond setup).") }

    let unread = all.filter { $0.isJob && $0.unread }
    if !unread.isEmpty {
        print("\n\(C.bold)Inbox\(C.reset)")
        for j in unread { print("  \(pad(j.key, 8)) \(StreamParser.oneLine(j.note ?? j.title ?? "", 100))") }
    }
    let notes = try store.notes()
    if !notes.isEmpty {
        print("\n\(C.bold)Your notes\(C.reset)")
        for n in notes { print("  \(pad(String(n.id), 4)) \(n.text)") }
    }
}

func usage() {
    print("""
    \(C.bold)cond\(C.reset) — Conductor hub CLI

    Tickets
      cond run <KEY> [--repo PATH]...            start a worker now (skips the queue)
      cond new --project KEY --title T --description-file F [--type Story|Task|Bug] [--run|--queue] [--repo PATH]
                                                 no ticket yet: create it in Jira (assigned to you, To Do), then start it
      cond queue <KEY>... [--priority N]         queue tickets; the hub starts them as slots free up
      cond unqueue <KEY>                         take a ticket out of the queue
      cond prioritize <KEY> <N>                  higher runs first
      cond answer <KEY> "text"                   answer a worker's question and resume it
      cond resume <KEY>                          resume (e.g. after the BA replied)
      cond stop <KEY>                            stop a running worker

    Looking
      cond status                                the floor, open questions, hub state
      cond brief                                 morning brief: meetings, waiting, floor, PRs, Jira, notes
      cond watch <KEY>                           read-only live feed of a worker
      cond why <KEY>                             full timeline of a ticket or job
      cond ask <KEY> "question"                  quick question to a stopped worker (doesn't change it)
      cond open <KEY>                            talk to a stopped worker (claude --resume)
      cond log [N]                               recent hub events
      cond jira                                  your open Jira tickets (read-only)
      cond releases ["text"|KEY|tag] [--prod|--stag] [--web|--app] [--repo NAME] [--refresh]
                                                 app releases (vX.Y.Z+N tags): which has a ticket/feature, or a release's note

    Jobs and notes
      cond job <recipe> "input" [--repo PATH]    ad-hoc job; `cond job` lists recipes
      cond review <PR link> [KEY] [--dry-run]    run your PR review skill; posts one review comment
      cond inbox / cond report <JOB-n>           job reports
      cond inbox read|unread|archive|restore <JOB-n>…   manage them (also: read all, archive read, inbox archived)
      cond note "text" / cond note / cond note done <id>

    Hub
      cond config [name [value]]                 settings (auto, concurrency, wip, caps, …)
      cond auto on|off                           pick up assigned To Do tickets by itself
      cond setup [--check]                       first-run checklist: logins, Jira, repos, hub
      cond maint [on|off|touch FILE]             the technician in the office (hub maintenance)
      cond office                                open the office app
      cond skills [ROLE SKILL|default] [--list]  which of your skills workers use (dev, review, investigate, logs)
      cond daemon                                run the hub loop (launchd does this)
    """)
}

// MARK: - main

let argv = Array(CommandLine.arguments.dropFirst())
let rest = Array(argv.dropFirst())
func needKey() -> String {
    guard let k = rest.first.flatMap(validKey) else { usage(); exit(1) }
    return k
}

do {
    switch argv.first ?? "help" {
    case "run": try cmdRun(rest)
    case "queue", "q": try cmdQueue(rest)
    case "new": try cmdNew(rest)
    case "unqueue": try cmdUnqueue(needKey())
    case "prioritize", "prio":
        guard rest.count >= 2, let n = Int(rest[1]) else { die("usage: cond prioritize <KEY> <N>") }
        try cmdPrioritize(needKey(), n)
    case "_supervise": try cmdSupervise(rest)
    case "status", "s": try cmdStatus()
    case "brief", "b": try cmdBrief()
    case "watch", "w": try cmdWatch(needKey())
    case "why": try cmdWhy(needKey())
    case "ask":
        let k = needKey(); let q = rest.dropFirst().joined(separator: " ")
        if q.isEmpty { die("usage: cond ask \(k) \"question\"") }
        try cmdAsk(k, q)
    case "answer":
        let k = needKey()
        let text = rest.dropFirst().joined(separator: " ")
        if text.isEmpty { die("usage: cond answer \(k) \"your answer\"") }
        try cmdAnswer(k, text)
    case "resume":
        try cmdAnswer(needKey(), "The BA has replied on Jira (or the blocker is cleared). Re-read the ticket and its comments, then continue.",
                      eventText: "Resumed by you")
    case "open": try cmdOpen(needKey())
    case "stop": try cmdStop(needKey())
    case "log": try cmdLog(Int(rest.first ?? "") ?? 20)
    case "job": try cmdJob(rest)
    case "wait": try cmdWait(rest)
    case "_summarize": for k in rest { print("\(k.uppercased()): \(ReportSummary.ensure(k.uppercased()) ?? "(none: no report, too short, or failed)")\n") }
    case "review": try cmdReview(rest)
    case "maint": try cmdMaint(rest)
    case "_maint-hook": maintHook()
    case "_artifact-guard": artifactGuardHook()
    case "_conductor-settings": print(ArtifactGuard.settingsJSON)
    case "_conductor-tools":   // for the `conductor` launcher: comma-joined allow / deny lists
        switch rest.first {
        case "deny": print(ConductorTools.disallow.joined(separator: ","))
        case "mcp": print(ConductorTools.mcpConfig)
        case "dirs": print(ConductorTools.addDirs.joined(separator: "\n"))
        default: print(ConductorTools.allow.joined(separator: ","))
        }
    case "inbox": try cmdInbox(rest)
    case "report": try cmdReport(rest.first?.uppercased() ?? "")
    case "note", "notes", "todo": try cmdNote(rest)
    case "notebook":
        let text = (try? String(contentsOf: Paths.notebook, encoding: .utf8)) ?? ""
        print(text.isEmpty ? "The notebook is empty. Write in it from the office (the open notebook by the conductor's desk)." : text)
    case "config": try cmdConfig(rest)
    case "auto":
        guard let v = rest.first, ["on", "off"].contains(v) else { die("usage: cond auto on|off") }
        try cmdConfig(["auto", v])
    case "daemon": Daemon.runForever()
    case "_saveenv": try Daemon.saveEnv(); print("Saved shell environment for the hub daemon.")
    case "snapshot": print(try Snapshot.json(store: try Store()))
    case "setup": try cmdSetup(rest)
    case "skills": try cmdSkills(rest)
    case "_setup-scan":   // JSON: what the repo finder suggests (read-only)
        let (s, u) = Setup.scanRepos()
        let d = try JSONSerialization.data(withJSONObject: ["suggestions": s, "unmatched": u], options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: d, as: UTF8.self))
    case "_render":
        for l in try Setup.render(overwrite: rest.contains("--overwrite")) { print(l) }
    case "jira":
        guard let cfg = JiraConfig.load() else { die("Jira not set up. Run `cond setup` (or open the office → Setup).") }
        let store = try Store()
        for i in try Jira.search(cfg) {
            let key = i["key"] as? String ?? ""
            let worker = (try? store.ticket(key)).flatMap { $0 }.map { " \(stageColor($0.stage))[\($0.stage.rawValue)]\(C.reset)" } ?? ""
            print("\(pad(key, 13)) \(pad(i["status"] as? String ?? "", 14)) \(StreamParser.oneLine(i["summary"] as? String ?? "", 70))\(worker)")
        }
    case "releases", "release", "rel": try cmdReleases(rest)
    case "office":
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", "Conductor Office"]; try p.run(); p.waitUntilExit()
    default: usage()
    }
} catch {
    die("\(error)")
}

extension Daemon {
    static func runForever() -> Never {
        do { try Daemon().run() } catch { die("daemon: \(error)") }
    }
}
