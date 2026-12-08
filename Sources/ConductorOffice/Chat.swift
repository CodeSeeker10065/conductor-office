import Foundation
import ConductorCore

/// The conductor chats inside the office. Every conversation ("thread") is one Claude Code session in
/// ~/.conductor/conductor, the same folder the `conductor` Terminal launcher uses, so a thread can move between
/// the panel and Terminal. Each message runs one headless turn (`claude -p … --resume <id>`); threads run
/// independently, so you can ask in one while another is still answering.
final class ConductorChat {
    static let dir = Paths.root.appendingPathComponent("conductor")
    static var sessionsDir: URL {
        let enc = dir.path.map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        return Paths.home.appendingPathComponent(".claude/projects/\(enc)")
    }

    private final class Run {
        let proc: Process
        var buffer = Data()
        var stderrText = ""
        init(_ p: Process) { proc = p }
    }

    private let emit: ([String: Any]) -> Void
    private var runs: [String: Run] = [:]
    /// Titles for brand-new threads whose transcript isn't on disk yet.
    private var pendingTitles: [String: String] = [:]

    init(emit: @escaping ([String: Any]) -> Void) { self.emit = emit }

    func isBusy(_ thread: String) -> Bool { runs[thread] != nil }
    var anyBusy: Bool { !runs.isEmpty }

    /// Session ids are UUIDs; anything else is dropped so it can't reach the command line.
    static func clean(_ id: String?) -> String? {
        guard let id, !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else { return nil }
        return id.lowercased()
    }

    static func file(_ id: String) -> URL { sessionsDir.appendingPathComponent("\(id).jsonl") }
    static func exists(_ id: String) -> Bool { FileManager.default.fileExists(atPath: file(id).path) }
    static func newId() -> String { UUID().uuidString.lowercased() }

    /// Prepended (once) to the next message of a chat whose last turn predates the current conductor.md: an old
    /// chat otherwise trusts its own earlier replies ("I can't create tickets") over the updated prompt.
    /// `history` strips it so the page shows only what the user typed.
    static let updateNote = """
    <conductor-update>Your instructions (the system prompt) changed since your last reply in this chat. Where your \
    earlier replies here conflict with them, those replies are out of date: do not repeat an earlier "I can't" — \
    re-check the current instructions and tools, and try. Then answer the message below.</conductor-update>


    """

    /// True when resuming a chat whose transcript was last written before conductor.md was (re)installed.
    static func promptChangedSince(_ id: String, resume: Bool) -> Bool {
        guard resume else { return false }
        let fm = FileManager.default
        func mtime(_ path: String) -> Date? { (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
        guard let prompt = mtime(Paths.root.appendingPathComponent("conductor.md").path),
              let chat = mtime(file(id).path) else { return false }
        return prompt > chat
    }

    /// Send `text` in `thread`; a missing/unknown thread starts a new conversation. `nonce` is echoed back in the
    /// "start" event so the page can adopt the id of a thread it just created.
    func send(_ text: String, thread: String?, nonce: String?) {
        let id = Self.clean(thread) ?? Self.newId()
        guard runs[id] == nil else {
            emit(["kind": "error", "thread": id, "text": "Still answering in this chat. Stop it first or wait."]); return
        }
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        let resume = Self.exists(id)
        if !resume { pendingTitles[id] = Self.titleFrom(text) }

        var args = ["claude", "-p", Self.promptChangedSince(id, resume: resume) ? Self.updateNote + text : text]
        args += resume ? ["--resume", id] : ["--session-id", id]
        args += ["--output-format", "stream-json", "--verbose",
                 "--append-system-prompt-file", Paths.root.appendingPathComponent("conductor.md").path,
                 "--strict-mcp-config", "--mcp-config", ConductorTools.mcpConfig,
                 "--permission-mode", "dontAsk",
                 // Same rules as the Terminal chat. Headless sessions don't get the Artifact tool, so the page sends
                 // artifact links to Terminal (same thread) instead.
                 "--settings", ArtifactGuard.settingsJSON,
                 "--allowedTools", ConductorTools.allow.joined(separator: ","),
                 "--disallowedTools", (ConductorTools.disallow + ["AskUserQuestion"]).joined(separator: ",")]
        for d in ConductorTools.addDirs { args += ["--add-dir", d] }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = args
        p.currentDirectoryURL = Self.dir
        var env = ProcessInfo.processInfo.environment
        if let data = try? Data(contentsOf: Paths.root.appendingPathComponent("env.json")),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: String] { env.merge(saved) { _, new in new } }
        env.removeValue(forKey: "CLAUDECODE")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        let run = Run(p)
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            DispatchQueue.main.async { self?.consume(d, id) }
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            DispatchQueue.main.async { run.stderrText += String(data: d, encoding: .utf8) ?? "" }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self else { return }
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                self.consume(out.fileHandleForReading.readDataToEndOfFile(), id)
                let failed = proc.terminationStatus != 0 && proc.terminationReason != .uncaughtSignal
                var msg: [String: Any] = ["kind": "end", "thread": id, "stopped": proc.terminationReason == .uncaughtSignal]
                if failed { msg["error"] = String(run.stderrText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)) }
                self.runs[id] = nil
                if Self.exists(id) { self.pendingTitles[id] = nil }
                self.emit(msg)
            }
        }
        do {
            try p.run()
            runs[id] = run
            var start: [String: Any] = ["kind": "start", "thread": id]
            if let nonce { start["nonce"] = nonce }
            emit(start)
        } catch {
            pendingTitles[id] = nil
            emit(["kind": "error", "thread": id, "text": "Couldn't start claude: \(error.localizedDescription)"])
        }
    }

    func stop(_ thread: String?) {
        guard let id = Self.clean(thread) else { return }
        runs[id]?.proc.terminate()
    }

    private func consume(_ data: Data, _ id: String) {
        guard !data.isEmpty, let run = runs[id] else { return }
        run.buffer.append(data)
        while let nl = run.buffer.firstIndex(of: 0x0A) {
            let line = run.buffer[run.buffer.startIndex..<nl]
            run.buffer.removeSubrange(run.buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(obj, id)
        }
    }

    private func handle(_ obj: [String: Any], _ id: String) {
        switch obj["type"] as? String {
        case "assistant":
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            for c in content {
                if c["type"] as? String == "text", let t = c["text"] as? String, !t.isEmpty {
                    emit(["kind": "text", "thread": id, "text": t])
                }
                if c["type"] as? String == "tool_use" {
                    let input = c["input"] as? [String: Any] ?? [:]
                    emit(["kind": "tool", "thread": id, "text": input["command"] as? String ?? (c["name"] as? String ?? "tool")])
                }
            }
        case "result":
            var m: [String: Any] = ["kind": "result", "thread": id]
            if let cost = obj["total_cost_usd"] as? Double { m["cost"] = cost }
            if obj["is_error"] as? Bool == true { m["error"] = obj["result"] as? String ?? "error" }
            emit(m)
        default: break
        }
    }

    // MARK: managing chats (rename, clear)

    static let archiveDir = Paths.root.appendingPathComponent("conductor-archive")
    private static let titlesFile = dir.appendingPathComponent("chat-titles.json")

    private static func customTitles() -> [String: String] {
        guard let d = try? Data(contentsOf: titlesFile),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: String] else { return [:] }
        return m
    }

    private static func saveTitles(_ m: [String: String]) {
        guard let d = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted]) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? d.write(to: titlesFile, options: .atomic)
    }

    /// Rename a chat in the office list (an empty title goes back to its first message).
    func rename(_ thread: String?, to title: String) {
        guard let id = Self.clean(thread) else { return }
        var m = Self.customTitles()
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        m[id] = t.isEmpty ? nil : String(t.prefix(80))
        Self.saveTitles(m)
    }

    /// Clear chats: their transcripts move to ~/.conductor/conductor-archive (kept, not deleted), so they leave the
    /// office list and the `conductor` Terminal picker. Chats still answering are skipped. Returns (cleared, skipped).
    func clear(_ threads: [String]) -> (Int, Int) {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.archiveDir, withIntermediateDirectories: true)
        var cleared = 0, skipped = 0
        var titles = Self.customTitles(), workers = Self.workerChats()
        for raw in threads {
            guard let id = Self.clean(raw) else { continue }
            if isBusy(id) { skipped += 1; continue }
            var moved = false
            for src in [Self.file(id), Self.sessionsDir.appendingPathComponent(id)] where fm.fileExists(atPath: src.path) {
                var dst = Self.archiveDir.appendingPathComponent(src.lastPathComponent)
                if fm.fileExists(atPath: dst.path) {
                    dst = Self.archiveDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(src.lastPathComponent)")
                }
                if (try? fm.moveItem(at: src, to: dst)) != nil { moved = true }
            }
            pendingTitles[id] = nil
            titles[id] = nil
            workers = workers.filter { $0.value["thread"] != id }
            if moved { cleared += 1 }
        }
        Self.saveTitles(titles)
        if let d = try? JSONSerialization.data(withJSONObject: workers, options: [.prettyPrinted]) {
            try? d.write(to: Self.workerChatsFile, options: .atomic)
        }
        return (cleared, skipped)
    }

    // MARK: one chat per waiting worker

    private static let workerChatsFile = dir.appendingPathComponent("worker-chats.json")

    /// key → ["thread": id, "q": the question it was opened for]
    private static func workerChats() -> [String: [String: String]] {
        guard let d = try? Data(contentsOf: workerChatsFile),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: [String: String]] else { return [:] }
        return m
    }

    private static func saveWorkerChat(_ key: String, thread: String, q: String) {
        var m = workerChats()
        m[key] = ["thread": thread, "q": q]
        if let d = try? JSONSerialization.data(withJSONObject: m, options: [.prettyPrinted]) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? d.write(to: workerChatsFile, options: .atomic)
        }
    }

    /// The chat for a worker that's waiting on the user: reuse it while the question is the same (just reopen it);
    /// otherwise ask the conductor to summarise the problem there and relay the user's reply with `cond answer`.
    /// Returns the thread id to show.
    func openWorkerChat(_ t: Ticket) -> String {
        let q = String((t.question ?? t.note ?? t.stage.rawValue).prefix(300))
        if let prev = Self.workerChats()[t.key], let id = Self.clean(prev["thread"]),
           Self.exists(id) || isBusy(id), prev["q"] == q || isBusy(id) {
            return id
        }
        let id = Self.clean(Self.workerChats()[t.key]?["thread"]).flatMap { Self.exists($0) ? $0 : nil } ?? Self.newId()
        let what = t.isJob ? "job" : "worker"
        let prompt: String
        if t.stage == .needs || t.stage == .unclear {
            prompt = """
            \(t.key) is waiting on me (\(t.title ?? what)). Run `cond why \(t.key)` and give me a short summary: what the \
            \(what) is doing, what exactly it's asking and why it stopped, the options, and its recommendation if it gave \
            one. If the question alone isn't clear enough, get the missing context with `cond ask \(t.key) "…"` first. \
            Then wait for my reply. When I answer, pass it on with `cond answer \(t.key) "…"` (my decision, plus any \
            detail needed to make it unambiguous) and confirm in one line. Never answer for me.
            """
        } else {
            prompt = """
            \(t.key) \(t.stage == .stalled ? "stalled" : "failed") (\(t.title ?? what)). Run `cond why \(t.key)` and tell me \
            briefly what went wrong and what you suggest: resume it with guidance (`cond answer \(t.key) "…"`), restart it, \
            or stop it. Wait for my decision before running anything that changes it.
            """
        }
        Self.saveWorkerChat(t.key, thread: id, q: q)
        send(prompt, thread: id, nonce: nil)
        return id
    }

    /// A chat about a finished job's report: the conductor reads it (`cond report`) and gives the gist, then takes
    /// follow-up questions. Reopens the same chat on later clicks.
    func openReportChat(_ t: Ticket) -> String {
        if let prev = Self.workerChats()[t.key], let id = Self.clean(prev["thread"]), prev["q"] == "report",
           Self.exists(id) || isBusy(id) {
            return id
        }
        // Started from a chat: continue in that chat instead of opening a new one.
        let origin = (try? String(contentsOf: Paths.originThread(t.key), encoding: .utf8))
            .flatMap { Self.clean($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .flatMap { Self.exists($0) ? $0 : nil }
        if let origin, isBusy(origin) { return origin }   // still answering there: just show it
        let id = origin ?? Self.newId()
        let prompt = """
        \(t.key) (\(t.title ?? "job")) finished and its report is in my inbox. Run `cond report \(t.key)` and give me the \
        gist in 3–5 short lines: the answer, anything that needs my decision or action, and any follow-up you'd suggest \
        (a job or ticket to queue). Then answer my questions about it.
        """
        Self.saveWorkerChat(t.key, thread: id, q: "report")
        send(prompt, thread: id, nonce: nil)
        return id
    }

    // MARK: threads and history (from the session transcripts, so Terminal and office turns both show)

    static func titleFrom(_ text: String) -> String {
        let one = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let t = one.trimmingCharacters(in: .whitespaces)
        return t.count > 60 ? String(t.prefix(57)) + "…" : (t.isEmpty ? "New chat" : t)
    }

    /// First real user message of a transcript (skips command/caveat wrappers), read from the head of the file.
    private static func title(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 256 * 1024)) ?? Data()
        for line in head.split(separator: 0x0A) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  obj["type"] as? String == "user", obj["isMeta"] as? Bool != true, obj["isSidechain"] as? Bool != true
            else { continue }
            let message = obj["message"] as? [String: Any] ?? [:]
            var text = message["content"] as? String
            if text == nil, let arr = message["content"] as? [[String: Any]] {
                text = arr.first { $0["type"] as? String == "text" }?["text"] as? String
            }
            if let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, !t.hasPrefix("<") { return titleFrom(t) }
        }
        return nil
    }

    /// Conversations, newest first: [{id, title, updated (ms), busy}].
    func threads(limit: Int = 200) -> [[String: Any]] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: Self.sessionsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let custom = Self.customTitles()
        var list: [(id: String, title: String, date: Date)] = []
        var seen = Set<String>()
        for f in files where f.pathExtension == "jsonl" {
            guard let id = Self.clean(f.deletingPathExtension().lastPathComponent) else { continue }
            let date = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard let title = custom[id] ?? Self.title(of: f) ?? pendingTitles[id] else { continue }
            list.append((id, title, date)); seen.insert(id)
        }
        for (id, title) in pendingTitles where !seen.contains(id) { list.append((id, title, Date())) }
        list.sort { $0.date > $1.date }
        return list.prefix(limit).map {
            ["id": $0.id, "title": $0.title, "updated": Int($0.date.timeIntervalSince1970 * 1000), "busy": runs[$0.id] != nil]
        }
    }

    static func history(_ thread: String?, limit: Int) -> [[String: Any]] {
        guard let id = clean(thread), let text = try? String(contentsOf: file(id), encoding: .utf8) else { return [] }
        var msgs: [[String: Any]] = []
        for line in text.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if obj["isSidechain"] as? Bool == true || obj["isMeta"] as? Bool == true { continue }
            let type = obj["type"] as? String
            let message = obj["message"] as? [String: Any] ?? [:]
            var parts: [String] = []
            if let s = message["content"] as? String { parts = [s] }
            else if let arr = message["content"] as? [[String: Any]] {
                parts = arr.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            }
            var body = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if type == "user", body.hasPrefix("<conductor-update>"), let end = body.range(of: "</conductor-update>") {
                body = String(body[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !body.isEmpty, type == "user" || type == "assistant" else { continue }
            if type == "user", body.hasPrefix("<") { continue }   // command / caveat wrappers
            let role = type == "user" ? "you" : "conductor"
            if role == "conductor", var last = msgs.last, last["role"] as? String == "conductor" {
                last["text"] = (last["text"] as? String ?? "") + "\n\n" + body
                msgs[msgs.count - 1] = last
            } else {
                msgs.append(["role": role, "text": body])
            }
        }
        return Array(msgs.suffix(limit))
    }
}
