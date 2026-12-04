import Foundation

/// A short, plain-language version of a job report (the user's `wtf` rules), written once next to the report so the
/// inbox can show it above the full text. Made by a tool-less, cheap `claude -p` run.
public enum ReportSummary {
    static let rules = """
    Re-explain the job report below in plain text for a busy reader. Rules (from the user's `wtf` skill):
    - Use ONLY what is in the report. If the report is unclear on a point, say so plainly instead of guessing.
    - Plain language a non-developer could follow. Keep file names, ticket IDs, PR numbers and errors, but explain \
    them in a few words.
    - No headings, no tables, no code blocks. Short paragraphs or at most 5 short bullets. Under ~120 words.
    - Structure: 1) what it is / what was found, 2) why (only if relevant), 3) what to do next / what it means for me.
    - Don't add opinions or recommendations that aren't in the report. No preface like "Here's a summary".
    Reply with the summary only.

    REPORT:
    """

    public static func load(_ key: String) -> String? {
        guard let s = try? String(contentsOf: Paths.reportSummary(key), encoding: .utf8),
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }

    /// Make and save the summary if there's a report and no summary yet. Blocking (~10–30 s). Returns the summary.
    @discardableResult
    public static func ensure(_ key: String) -> String? {
        if let s = load(key) { return s }
        guard let report = try? String(contentsOf: Paths.report(key), encoding: .utf8),
              !report.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // Short reports don't need one.
        if report.count < 700 { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude", "-p", "--model", "haiku", "--output-format", "text", "--no-session-persistence",
                       "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, "--permission-mode", "dontAsk",
                       "--disable-slash-commands"]
        p.currentDirectoryURL = Paths.workerDir(key)
        var env = ProcessInfo.processInfo.environment
        if let d = try? Data(contentsOf: Paths.root.appendingPathComponent("env.json")),
           let saved = try? JSONSerialization.jsonObject(with: d) as? [String: String] { env.merge(saved) { _, new in new } }
        env.removeValue(forKey: "CLAUDECODE")
        env["PATH"] = "\(Paths.home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: timer)
        let input = rules + "\n" + String(report.prefix(60_000))
        DispatchQueue.global().async {
            inp.fileHandleForWriting.write(Data(input.utf8)); try? inp.fileHandleForWriting.close()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); timer.cancel()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.terminationStatus == 0, !text.isEmpty, text.count < 3000 else { return nil }
        try? text.write(to: Paths.reportSummary(key), atomically: true, encoding: .utf8)
        return text
    }
}
