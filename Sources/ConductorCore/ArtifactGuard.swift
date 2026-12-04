import Foundation

/// The conductor may READ claude.ai artifacts (Claude Code's built-in Artifact tool), never change them.
/// Enforced by a PreToolUse hook (`cond _artifact-guard`) loaded with `claude --settings`, not by the prompt.
/// Note: Claude Code offers the Artifact tool only to interactive sessions, so in practice this is the
/// `conductor` Terminal chat; the office panel (headless) hands artifact links over to it.
public enum ArtifactGuard {
    /// Artifact actions that only read.
    public static let allowedActions: Set<String> = ["read", "list"]

    /// Settings JSON for `claude --settings`: the guard hook. If `cond` is missing the hook exits 2 (blocks).
    public static let settingsJSON: String = {
        let hook: [String: Any] = ["type": "command", "command": #""$HOME/.local/bin/cond" _artifact-guard || exit 2"#, "timeout": 5]
        let obj: [String: Any] = ["hooks": ["PreToolUse": [["matcher": "Artifact|ArtifactComments|ArtifactData", "hooks": [hook]]]]]
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }()

    /// Allowed-tool rules that go with the guard: the tool itself, plus reading the file a large read is saved to
    /// (it lands in the session's scratchpad under the system temp dir).
    public static let allowRules = ["Artifact", "Read(//private/tmp/claude-*/**)", "Read(//tmp/claude-*/**)"]

    static let linkRe = try! NSRegularExpression(pattern: #"https://claude\.ai/(?:code/)?artifact/[A-Za-z0-9_-]+"#)

    /// Does this text contain a claude.ai artifact link?
    public static func containsLink(_ s: String) -> Bool {
        linkRe.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// nil when the call may go ahead, else why it is blocked (shown to the model).
    public static func check(toolName: String, input: [String: Any]) -> String? {
        guard toolName == "Artifact" else {
            return "\(toolName) is off for the conductor: it can read artifacts, not comment on them or change their data."
        }
        let action = (input["action"] as? String ?? "publish").lowercased()   // no action = publish
        if allowedActions.contains(action) && input["asset"] as? Bool != true { return nil }
        return "The conductor can only read artifacts (Artifact action \"read\" or \"list\"); \"\(action)\" is blocked. "
            + "Tell the user what you would change and let them do it in their own session."
    }
}
