import Foundation
import Darwin
import ConductorCore

/// `cond setup`: the same checklist as the office's Setup window, in Terminal. Walks through whatever is
/// missing: runs the login commands (with your OK), asks for Jira, finds your repos.
///   cond setup              interactive walkthrough
///   cond setup --check      print the checklist only (exit 1 if something is missing)
///   cond setup --jira       (re)connect Jira even if it works
///   cond setup --repos      look for repos even if some are mapped
///   cond setup --from-env   save JIRA_BASE_URL / JIRA_EMAIL / JIRA_API_TOKEN from this shell (used by build-app.sh)
func cmdSetup(_ args: [String]) throws {
    if args.contains("--from-env") {
        guard let cfg = JiraConfig.fromEnv() else { die("set JIRA_BASE_URL, JIRA_EMAIL and JIRA_API_TOKEN in this shell first") }
        let name = try Setup.connectJira(site: cfg.baseURL, email: cfg.email, token: cfg.token)
        print("\(C.green)●\(C.reset) Jira connected as \(name) (\(cfg.site))")
        return
    }
    if args.contains("--check") {
        print("Checking (the workers' Jira login starts Claude Code for a few seconds)…")
        let items = Setup.check()
        printChecklist(items)
        exit(items.allSatisfy(\.ok) ? 0 : 1)
    }
    guard isatty(0) != 0 else { die("`cond setup` asks questions; run it in Terminal (or use `cond setup --check`)") }

    print("\(C.bold)Conductor setup\(C.reset): checking what workers need. Nothing is changed without asking.\n")
    var items = Setup.check(skip: ["workersJira"])
    printChecklist(items)
    print("\(C.dim)  … checking the workers' Jira login (starts Claude Code for a few seconds)\(C.reset)")
    items.insert(Setup.checkOne("workersJira"), at: min(3, items.count))
    printChecklist([items.first { $0.id == "workersJira" }!])
    print("")

    let forceJira = args.contains("--jira"), forceRepos = args.contains("--repos")
    for id in Setup.order {
        guard let item = items.first(where: { $0.id == id }) else { continue }
        let force = (id == "jira" && forceJira) || (id == "repos" && forceRepos)
        if item.ok && !force { continue }
        print("\(C.bold)\(item.title)\(C.reset)")
        switch id {
        case "jira": setupJira()
        case "repos": try setupRepos()
        default:
            print("  \(item.detail)")
            guard let fix = item.fix else { print("  Fix it, then run `cond setup` again.\n"); continue }
            if ask("  Run `\(fix)` now?", yes: true) {
                runInteractive(fix)
                let again = Setup.checkOne(id)
                printChecklist([again])
            }
        }
        print("")
    }

    let final = Setup.check()
    print("\(C.bold)Where things stand\(C.reset)")
    printChecklist(final)
    if final.allSatisfy(\.ok) {
        print("\nAll set. Queue a ticket with `cond queue KEY`, or open the office: `cond office`.")
    } else {
        print("\nRun `cond setup` again after fixing the ✗ items (or use the Setup window in the office).")
    }
}

private func printChecklist(_ items: [Setup.Item]) {
    for i in items {
        let mark = i.ok ? "\(C.green)✓\(C.reset)" : "\(C.red)✗\(C.reset)"
        print("  \(mark) \(pad(i.title, 20)) \(C.dim)\(i.detail)\(C.reset)")
    }
}

private func prompt(_ q: String, default d: String = "") -> String {
    print(d.isEmpty ? "  \(q): " : "  \(q) [\(d)]: ", terminator: "")
    fflush(stdout)
    let s = (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return s.isEmpty ? d : s
}

private func ask(_ q: String, yes: Bool) -> Bool {
    let a = prompt(q + (yes ? " (Y/n)" : " (y/N)")).lowercased()
    return a.isEmpty ? yes : a.hasPrefix("y")
}

/// Hidden input (Atlassian API tokens are ~200 characters, longer than getpass allows).
private func secret(_ q: String) -> String {
    var buf = [CChar](repeating: 0, count: 2048)
    guard readpassphrase("  \(q): ", &buf, buf.count, RPP_ECHO_OFF) != nil else { return "" }
    return String(cString: buf).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Run a login command with this terminal, through a login shell (for the user's PATH).
private func runInteractive(_ command: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-lc", command]
    p.environment = Setup.toolEnv
    do { try p.run(); p.waitUntilExit() } catch { print("  Couldn't run it: \(error)") }
}

private func setupJira() {
    let ws = Setup.workspace()
    let gitEmail: String = {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["config", "--global", "user.email"]
        p.standardOutput = out; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        p.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }()
    print("  Needs your Jira site, your Atlassian email and an API token.")
    print("  Make a token at \(Setup.tokenPage) (Create API token, copy it).")
    for attempt in 1...3 {
        let site = prompt("Jira site (e.g. your-company.atlassian.net)", default: ws["jiraSite"] as? String ?? "")
        let email = prompt("Email", default: JiraConfig.load()?.email ?? gitEmail)
        let token = secret("API token (hidden)")
        do {
            let name = try Setup.connectJira(site: site, email: email, token: token)
            print("  \(C.green)✓\(C.reset) Connected as \(name). Saved to ~/.conductor/jira.json (readable only by you).")
            return
        } catch {
            print("  \(C.red)✗\(C.reset) \(error)")
            if attempt < 3 && !ask("  Try again?", yes: true) { return }
        }
    }
}

private func setupRepos() throws {
    print("  Looking through your usual code folders for repos whose branches or commits name Jira tickets…")
    let (found, unmatched) = Setup.scanRepos()
    var picks: [[String: String]] = []
    let fresh = found.filter { ($0["mapped"] as? Bool) != true }
    if fresh.isEmpty { print("  No new repos found.") }
    for s in fresh {
        let key = s["project"] as? String ?? "", path = s["path"] as? String ?? ""
        let target = s["targetBranch"] as? String ?? ""
        let line = "\(C.bold)\(key)\(C.reset) → \(path)  \(C.dim)\(s["desc"] as? String ?? "") · \(s["hits"] as? Int ?? 0) mentions · PRs into \(target.isEmpty ? "?" : target)\(C.reset)"
        if ask("  \(line)", yes: true) {
            let t = prompt("    PR target branch", default: target)
            picks.append(["project": key, "path": path, "desc": s["desc"] as? String ?? "", "targetBranch": t])
        }
    }
    for key in unmatched {
        let path = prompt("No repo found for \(key) (you have open tickets there). Its folder (Enter to skip)")
        guard !path.isEmpty else { continue }
        guard let info = Setup.inspect(path) else { print("  \(C.red)✗\(C.reset) \(path) isn't a git repo."); continue }
        let t = prompt("    PR target branch", default: info.targetBranch)
        picks.append(["project": key, "path": info.path, "desc": info.desc, "targetBranch": t])
    }
    if !picks.isEmpty {
        try Setup.saveRepos(picks)
        print("  \(C.green)✓\(C.reset) Saved \(picks.count) to ~/.conductor/repo-map.json. Edit the descriptions there any time.")
    }
}
