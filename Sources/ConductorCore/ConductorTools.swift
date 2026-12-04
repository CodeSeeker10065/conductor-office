import Foundation

/// What the conductor chat may run (office panel and the `conductor` Terminal launcher share this list).
/// It acts only through `cond`, but may READ GitHub/GitLab so it can answer "what's in this PR?" itself.
public enum ConductorTools {
    /// Read-only PR/MR and repo lookups. Writes through `gh api` are denied by `ghApiWriteDeny`.
    public static let readOnlyGit = [
        "Bash(gh pr view:*)", "Bash(gh pr diff:*)", "Bash(gh pr checks:*)", "Bash(gh pr list:*)", "Bash(gh pr status:*)",
        "Bash(gh repo view:*)", "Bash(gh search:*)", "Bash(gh issue view:*)", "Bash(gh run view:*)", "Bash(gh run list:*)",
        "Bash(gh api repos/*/contents/*)", "Bash(gh api repos/*/pulls/*)", "Bash(gh api repos/*/issues/*)",
        "Bash(glab mr view:*)", "Bash(glab mr diff:*)", "Bash(glab mr list:*)",
    ]

    /// `gh api` turns into a write with -X/--method or any field/input flag (fields switch it to POST).
    public static let ghApiWriteDeny = [
        "Bash(gh api repos/* -X*)", "Bash(gh api repos/* --method*)", "Bash(gh api repos/* -f*)",
        "Bash(gh api repos/* -F*)", "Bash(gh api repos/* --field*)", "Bash(gh api repos/* --raw-field*)",
        "Bash(gh api repos/* --input*)",
    ]

    /// The conductor reads like a job worker does: repos (Read/Grep/Glob, read-only git), read-only skills and
    /// sub-agents, the web, and Jira through the Atlassian MCP. It still can't change code or PRs itself (edits and
    /// PR/MR writes stay denied); real work goes to `cond run` / `cond job`. Jira: read, plus creating a ticket.
    public static var allow: [String] {
        Array(NSOrderedSet(array: ["Bash(cond:*)", "Bash(grep:*)"]
            + readOnlyGit + Recipe.readOnlyTools + jiraTicketTools + ArtifactGuard.allowRules)) as! [String]
    }

    /// Creating a ticket for work that has none (only after the user says yes; the prompt holds that rule):
    /// create, fill in fields, assign, move to To Do, link related tickets. Deletes and comments stay denied.
    static let jiraTicketTools = ["mcp__jira__createJiraIssue", "mcp__jira__editJiraIssue",
                                  "mcp__jira__transitionJiraIssue", "mcp__jira__executeWrite"]

    public static let disallow = [
        "Edit", "MultiEdit", "Write", "NotebookEdit", "CronCreate", "ScheduleWakeup", "ArtifactComments", "ArtifactData",
        "EnterPlanMode", "Bash(git branch -d*)", "Bash(git branch -D*)", "Bash(git branch --delete*)",
        "Bash(git branch -m*)", "Bash(git branch -M*)",
    ] + ghApiWriteDeny + ["mcp__jira__executeDestructive", Recipe.jiraCommentTool]

    /// MCP for the conductor: the workers' Jira server (read tools only, see `allow`) when it is set up, else none.
    public static var mcpConfig: String {
        FileManager.default.fileExists(atPath: Paths.workersMcp.path) ? Paths.workersMcp.path : #"{"mcpServers":{}}"#
    }

    /// Folders the conductor may read besides its own: where the repos live.
    public static var addDirs: [String] { [Paths.home.appendingPathComponent("Documents").path] }
}
