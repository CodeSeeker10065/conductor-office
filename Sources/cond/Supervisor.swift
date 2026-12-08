import Foundation
import ConductorCore

/// Infers the office stage from the worker's tool calls.
struct StageTracker {
    var stage: Stage
    var jiraSeen = false
    var prOpened = false

    /// Returns the (possibly unchanged) stage, a short note, and whether the stage changed.
    mutating func observe(name: String, input: [String: Any]) -> (Stage, String, Bool) {
        let cmd = input["command"] as? String ?? ""
        let file = (input["file_path"] as? String).map { ($0 as NSString).lastPathComponent } ?? ""
        var next: Stage?
        var note = StreamParser.describe(name: name, input: input)

        if name == "Skill" {
            next = .reading; note = "Running /\(input["skill"] as? String ?? "dev")"
        } else if name.lowercased().contains("jira") {
            jiraSeen = true
            if stage == .queued { next = .reading }
            if name.contains("getJiraIssue") { note = "Reading the ticket" }
            else if name.contains("addComment") { note = "Commenting on Jira" }
            else if name.contains("transition") { note = "Moving the Jira ticket" }
        } else if ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name) {
            next = .coding; note = (prOpened ? "Fixing review findings · " : "Editing ") + file
        } else if name == "Bash" {
            if cmd.contains("gh pr create") || cmd.contains("glab mr create") {
                next = .review; prOpened = true; note = "Opening the pull request"
            } else if Patterns.first(Patterns.build, in: cmd) != nil {
                next = .building; note = "Build check: " + StreamParser.oneLine(cmd, 70)
            } else if prOpened && (cmd.contains("gh pr comment") || cmd.contains("glab mr note") || cmd.contains("gh api")) {
                next = .review; note = "Posting a review round on the PR"
            } else if cmd.contains("git commit") { note = "Committing" }
            else if cmd.contains("git push") { note = "Pushing the branch" }
            else if cmd.contains("worktree add") { note = "Setting up a worktree" }
        } else if name == "Agent" || name == "Task" {
            if prOpened { next = .review; note = "Fresh-context review of the PR" }
            else if stage == .queued || stage == .reading { next = .planning; note = "Analysing with a sub-agent" }
        } else if ["Read", "Grep", "Glob"].contains(name) {
            if (stage == .reading || stage == .queued) && jiraSeen { next = .planning }
            if next == .planning || stage == .planning { note = "Reading the code · " + (file.isEmpty ? note : file) }
        }

        if let n = next, n != stage { stage = n; return (n, note, true) }
        return (stage, note, false)
    }
}

final class Supervisor {
    let key: String
    let store: Store
    let resumeSid: String?
    let prompt: String

    private let lock = NSLock()
    private var lastOutput = Date()
    private var stalled = false
    private var tracker: StageTracker
    private var pending: [String: (name: String, input: [String: Any])] = [:]
    private var sessionId: String?
    private var title: String?
    private var prUrl: String?
    private var lastNoteWrite = Date.distantPast
    private var final: (text: String, cost: Double, tokens: Int, isError: Bool)?

    private let ticket: Ticket?
    private var isJob: Bool { ticket?.isJob ?? false }

    init(key: String, resumeSid: String?, prompt: String) throws {
        self.key = key
        self.store = try Store()
        self.resumeSid = resumeSid
        self.prompt = prompt
        let t = try store.ticket(key)
        ticket = t
        tracker = StageTracker(stage: t?.stage ?? .queued)
        sessionId = resumeSid ?? t?.sessionId
        title = t?.title
        prUrl = t?.prUrl
        tracker.prOpened = prUrl != nil
        tracker.jiraSeen = resumeSid != nil
    }

    /// Arguments for `claude -p`. Tickets run the chosen ticket skill (/dev by default) in auto permission mode; jobs are read-only allowlists.
    private func claudeArgs() throws -> (args: [String], cwd: URL) {
        let lean = store.get(.leanMcp) == "on" && FileManager.default.fileExists(atPath: Paths.workersMcp.path)
        if isJob, let t = ticket, let recipe = Recipe.all[t.recipe ?? ""] {
            let input = (try? String(contentsOf: Paths.jobInput(key), encoding: .utf8)) ?? ""
            let short = StreamParser.oneLine(input, 200)
            let jobPrompt = resumeSid == nil
                ? recipe.prompt.replacingOccurrences(of: "{input_file}", with: Paths.jobInput(key).path)
                    .replacingOccurrences(of: "{input_short}", with: short)
                    .replacingOccurrences(of: "{pr_args}", with: Recipe.prArgs(input))
                    .replacingOccurrences(of: "{skill}", with: recipe.skill.map { r in r == .logs ? Skills.chosen(r) : Skills.slash(r) } ?? "")
                : prompt
            try (recipe.overlay ?? Recipe.jobOverlay).replacingOccurrences(of: "{key}", with: key)
                .write(to: Paths.context(key), atomically: true, encoding: .utf8)
            var a = [jobPrompt, "--output-format", "stream-json", "--verbose", "--permission-mode", "dontAsk",
                     "--append-system-prompt-file", Paths.context(key).path]
            if lean && !recipe.fullMcp { a += ["--strict-mcp-config", "--mcp-config", Paths.workersMcp.path] }
            if let sid = resumeSid { a += ["--resume", sid] }
            // The chosen log-search skill brings its own query scripts.
            var allow = recipe.allow + (recipe.skill == .logs ? Skills.scriptAllows(.logs) : [])
            // /pr-review --jira posts a short summary on the ticket; only then may the worker comment on Jira.
            let jiraComment = recipe.name == "review-pr" && input.contains("--jira")
            if jiraComment { allow.append(Recipe.jiraCommentTool) }
            a += ["--allowedTools"] + allow
            a += ["--disallowedTools", "Edit", "MultiEdit", "NotebookEdit", "AskUserQuestion", "EnterPlanMode"]
                + (recipe.allowWrite ? [] : ["Write"]) + recipe.deny + Recipe.readOnlyDeny
                + (jiraComment ? [] : [Recipe.jiraCommentTool])
            let repo = t.repo.map(Paths.expandTilde).flatMap { FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil }
            return (a, repo ?? Paths.workerDir(key))
        }
        var a = [prompt, "--output-format", "stream-json", "--verbose",
                 "--permission-mode", "auto",
                 "--append-system-prompt-file", Paths.context(key).path,
                 "--add-dir", Paths.home.appendingPathComponent("Documents").path]
        if lean { a += ["--strict-mcp-config", "--mcp-config", Paths.workersMcp.path] }
        if let sid = resumeSid { a += ["--resume", sid] }
        // Ticket workers never force-push, push straight to a shared branch, or merge a PR/MR.
        a += ["--disallowedTools", "AskUserQuestion", "EnterPlanMode", "CronCreate", "ScheduleWakeup",
              "Bash(git push --force:*)", "Bash(git push -f:*)", "Bash(git push --force-with-lease:*)",
              "Bash(git push origin --force:*)", "Bash(git push origin -f:*)",
              "Bash(git push origin main:*)", "Bash(git push origin master:*)",
              "Bash(git push origin develop:*)", "Bash(git push origin dev:*)",
              "Bash(git push origin staging:*)", "Bash(git push origin uat:*)",
              "Bash(gh pr merge:*)", "Bash(glab mr merge:*)"]
        return (a, Paths.worktree(key))
    }

    func run() throws -> Int32 {
        let (args, cwd) = try claudeArgs()
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude", "-p"] + args
        p.currentDirectoryURL = cwd
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.standardError
        try p.run()
        try store.setField(key, "pid", .int(Int64(p.processIdentifier)))

        FileManager.default.createFile(atPath: Paths.stream(key).path, contents: nil)
        let streamFile = try FileHandle(forWritingTo: Paths.stream(key))
        streamFile.seekToEndOfFile()

        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 30, repeating: 30)
        watchdog.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            let limit: TimeInterval = self.tracker.stage == .building ? 45 * 60 : 20 * 60
            if Date().timeIntervalSince(self.lastOutput) > limit, p.isRunning {
                self.stalled = true
                p.terminate()
            }
        }
        watchdog.resume()

        var buffer = Data()
        let reader = out.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            streamFile.write(chunk)
            buffer.append(chunk)
            lock.lock(); lastOutput = Date(); lock.unlock()
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                handle(line)
            }
        }
        p.waitUntilExit()
        watchdog.cancel()
        try? streamFile.close()
        try finish(exitCode: p.terminationStatus)
        return p.terminationStatus
    }

    private func handle(_ line: String) {
        for item in StreamParser.parse(line) {
            do {
                switch item {
                case .session(let sid):
                    if sessionId != sid { sessionId = sid; try store.setField(key, "session_id", .text(sid)) }
                case .toolUse(let id, let name, let input):
                    pending[id] = (name, input)
                    lock.lock()
                    let (stage, note, changed) = tracker.observe(name: name, input: input)
                    lock.unlock()
                    if changed {
                        try store.setStage(key, stage, note: note, event: ("stage", label(stage, note)))
                        lastNoteWrite = Date()
                    } else if Date().timeIntervalSince(lastNoteWrite) > 2 {
                        try store.setNote(key, note); lastNoteWrite = Date()
                    }
                case .toolResult(let id, let text, _):
                    guard let tool = pending.removeValue(forKey: id) else { break }
                    if title == nil, tool.name.contains("getJiraIssue"),
                       let s = Patterns.first(Patterns.jiraSummary, in: text, group: 1) {
                        title = s.replacingOccurrences(of: "\\\"", with: "\"")
                        try store.setField(key, "title", .text(title))
                    }
                    let cmd = tool.input["command"] as? String ?? ""
                    if prUrl == nil, cmd.contains("pr create") || cmd.contains("mr create"),
                       let url = Patterns.first(Patterns.prURL, in: text) {
                        prUrl = url
                        try store.setField(key, "pr_url", .text(url))
                        try store.append(key, "info", "Opened \(prLabel(url))")
                    }
                case .result(let text, let sid, let cost, let tokens, let isError):
                    final = (text, cost, tokens, isError)
                    if let sid, sid != sessionId { sessionId = sid; try store.setField(key, "session_id", .text(sid)) }
                case .text:
                    break
                }
            } catch {
                FileHandle.standardError.write(Data("store error: \(error)\n".utf8))
            }
        }
    }

    private func label(_ s: Stage, _ note: String) -> String {
        switch s {
        case .reading: return "Reading the ticket"
        case .planning: return "Planning"
        case .coding: return tracker.prOpened ? "Fixing review findings" : "Coding"
        case .building: return "Build check"
        case .review: return "In review · \(note)"
        default: return note
        }
    }

    private func prLabel(_ url: String) -> String {
        let n = url.split(separator: "/").last.map(String.init) ?? ""
        return url.contains("merge_requests") ? "MR !\(n)" : "PR #\(n)"
    }

    private func finish(exitCode: Int32) throws {
        let current = try store.ticket(key)
        if let f = final { try store.addUsage(key, tokens: f.tokens, cost: f.cost) }
        try store.setField(key, "pid", .int(nil))
        if current?.stage == .stopped { return }

        if stalled {
            try store.setStage(key, .stalled, note: "No output for too long; the worker was stopped",
                               question: "The worker went silent and was stopped. Resume it with `cond resume \(key)` or look at `cond watch \(key)`.",
                               event: ("alert", "Stalled · worker stopped by the watchdog"))
            notify("\(key) stalled", "The worker went silent and was stopped.")
            return
        }

        let text = final?.text ?? ""
        let body = text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.contains("AUTO-RESULT:") }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let detailBody = body.count > 1500 ? String(body.suffix(1500)) : body
        let result = AutoResult.find(in: text)
        try store.setField(key, "resume_next", .int(0))

        // Usage limit: park the ticket and pause dispatch until the reset; the daemon resumes it.
        if result == nil, let until = Self.usageLimitReset(in: text) {
            try store.set(.pausedUntil, String(Int(until)))
            try store.setField(key, "resume_next", .int(1))
            let f = DateFormatter(); f.timeStyle = .short
            try store.setStage(key, .queued, note: "Paused: Claude usage limit · resumes after \(f.string(from: Date(timeIntervalSince1970: until)))",
                               event: ("wait", "Usage limit hit · dispatch paused until \(f.string(from: Date(timeIntervalSince1970: until)))"))
            notify("Usage limit reached", "Conductor paused until \(f.string(from: Date(timeIntervalSince1970: until))); \(key) resumes then.")
            return
        }

        if isJob {
            if let r = result, r.status == .report || r.status == .prOpened {
                try body.write(to: Paths.report(key), atomically: true, encoding: .utf8)
                try store.setField(key, "unread", .int(1))
                try store.setStage(key, .done, note: r.detail, event: ("ok", "Report ready in your inbox · \(StreamParser.oneLine(r.detail, 80))"))
                notify("\(key) report ready", r.detail)
                ReportSummary.ensure(key)   // the short version the inbox shows on top (once)
                return
            }
        }

        switch result {
        case let r? where r.status == .prOpened:
            if prUrl == nil, let url = Patterns.first(Patterns.prURL, in: r.detail) {
                prUrl = url; try store.setField(key, "pr_url", .text(url))
            }
            try store.setStage(key, .done, note: "Done · \(prUrl.map(prLabel) ?? "PR") is waiting for your review",
                               event: ("ok", "Done · \(prUrl.map(prLabel) ?? "PR") ready for your review"))
            notify("\(key) is ready", "\(prUrl.map(prLabel) ?? "PR") is waiting for your review.")
        case let r? where r.status == .awaitingBa:
            try store.setStage(key, .ba, note: "Asked the BA on Jira", question: r.detail,
                               event: ("wait", "Asked the BA on Jira · worker exited, waiting"))
        case let r? where r.status == .blocked:
            let q = detailBody.isEmpty ? r.detail : "\(r.detail)\n\n\(detailBody)"
            try store.setStage(key, .needs, note: r.detail, question: q,
                               event: ("alert", "Needs your decision · worker exited, waiting"))
            notify("\(key) needs you", r.detail)
        case let r?:
            try store.setStage(key, .failed, note: r.detail, question: detailBody,
                               event: ("alert", "Failed · \(StreamParser.oneLine(r.detail, 80))"))
            notify("\(key) failed", r.detail)
        case nil:
            if final?.isError == true || exitCode != 0 || final == nil {
                let why = final == nil ? "The worker exited (code \(exitCode)) without a result." : StreamParser.oneLine(text, 300)
                try store.setStage(key, .failed, note: why, question: why,
                                   event: ("alert", "Failed · \(StreamParser.oneLine(why, 80))"))
                notify("\(key) failed", why)
            } else {
                try store.setStage(key, .unclear, note: "Finished without a result line",
                                   question: "The worker ended without an AUTO-RESULT line. Its last message:\n\n\(detailBody)",
                                   event: ("alert", "Unclear result · needs a look"))
                notify("\(key) needs a look", "The worker ended without a clear result.")
            }
        }
    }
}

extension Supervisor {
    static let usageRe = try! NSRegularExpression(
        pattern: #"(?i)(usage limit|limit reached|hit your limit|out of extra usage|rate.?limit(ed)?\b.*(reset|try again))"#)
    static let resetRe = try! NSRegularExpression(pattern: #"(?i)resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"#)

    /// When the final text looks like a usage-limit stop, return when to resume (parsed reset time, else +1h).
    static func usageLimitReset(in text: String) -> Double? {
        let r = NSRange(text.startIndex..., in: text)
        guard usageRe.firstMatch(in: text, range: r) != nil else { return nil }
        let now = Date()
        guard let m = resetRe.firstMatch(in: text, range: r),
              let hr = Range(m.range(at: 1), in: text), var hour = Int(text[hr]) else { return now.timeIntervalSince1970 + 3600 }
        let minute = Range(m.range(at: 2), in: text).flatMap { Int(text[$0]) } ?? 0
        if let ar = Range(m.range(at: 3), in: text) {
            let ap = text[ar].lowercased()
            if ap == "pm" && hour < 12 { hour += 12 }
            if ap == "am" && hour == 12 { hour = 0 }
        }
        var c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        c.hour = hour; c.minute = minute
        guard var d = Calendar.current.date(from: c) else { return now.timeIntervalSince1970 + 3600 }
        if d <= now { d = d.addingTimeInterval(86400) }
        return d.timeIntervalSince1970 + 60
    }
}

func notify(_ title: String, _ message: String) {
    func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "display notification \"\(esc(StreamParser.oneLine(message, 180)))\" with title \"Conductor\" subtitle \"\(esc(title))\""]
    try? p.run()
    p.waitUntilExit()
}
