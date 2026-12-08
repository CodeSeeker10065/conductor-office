import AppKit
import WebKit
import EventKit
import ConductorCore

/// The office window: the pixel page from mockup/office.html, fed a live snapshot every second.
/// Besides the hub DB it adds three read-only feeds: macOS Calendar (EventKit), Jira (REST) and GitHub PR states (gh).
final class AppDelegate: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow!
    private var web: WKWebView!
    private var timer: Timer?
    private var slowTimer: Timer?
    private var store: Store?

    private let events = EKEventStore()
    private var calendar: [String: Any] = ["status": "loading", "events": []]
    private var jira: [String: Any] = ["status": "loading", "issues": []]
    private var prStates: [String: [String: Any]] = [:]
    /// Jira releases (fix versions + their tickets); sent to the page only when the Releases shelf asks.
    private var releases: [String: Any]? = Releases.load()
    private var releasesFetching = false
    private var summarizing = Set<String>()
    private let summaryQueue = DispatchQueue(label: "conductor.office.summary")
    private var notified = Set<String>()
    private let work = DispatchQueue(label: "conductor.office.feeds")

    // Vinyl 33⅓ (the user's music player) broadcasts what it plays; the turntable in the office mirrors it.
    private static let vinylID = "com.tohjingwei.vinyl33"
    private var vinyl: [String: Any] = ["running": false, "playing": false, "title": "", "artist": ""]

    private lazy var chat = ConductorChat { [weak self] msg in
        self?.sendToPage("conductorChat", msg)
        if let k = msg["kind"] as? String, k == "start" || k == "end" { self?.sendThreads() }
    }

    /// The conversation list for the chat panel; `focus` tells the page to reload the open thread
    /// (it may have moved on in Terminal while the office was in the background).
    private func sendThreads(focus: Bool = false) {
        sendToPage("conductorThreads", ["threads": chat.threads(), "focus": focus])
    }

    private func sendHistory(_ thread: String?) {
        let id = ConductorChat.clean(thread)
        sendToPage("conductorChatHistory", ["thread": id ?? "", "messages": ConductorChat.history(id, limit: 40),
                                            "busy": id.map { chat.isBusy($0) } ?? false])
    }

    private func sendToPage(_ fn: String, _ value: Any) {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]), let js = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.\(fn) && window.\(fn)(\(js)[0])")
    }

    private var condPath: String { Bundle.main.url(forAuxiliaryExecutable: "cond")?.path ?? "cond" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "conductor")
        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1360, height: 940),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "Conductor's Office"
        window.backgroundColor = NSColor(red: 0.114, green: 0.102, blue: 0.169, alpha: 1)
        window.contentView = web
        window.center()
        window.setFrameAutosaveName("ConductorOfficeWindow")
        window.makeKeyAndOrderFront(nil)

        if let url = Bundle.main.url(forResource: "office", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        NSApp.activate(ignoringOtherApps: true)

        requestCalendar()
        watchVinyl()
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: events, queue: .main) { [weak self] _ in
            self?.refreshCalendar()
        }
        refreshSlow()
        slowTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.refreshSlow() }
        // Coming back from a Terminal chat (e.g. after it read an artifact): show those turns in the panel too.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self] _ in
            self?.sendThreads(focus: true)
            if let self, self.setupRecheckOnFocus { self.setupRecheckOnFocus = false; self.runSetupCheck() }
            if let self, Date().timeIntervalSince(self.lastPRRefresh) > 60 { self.refreshPRStates() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        push()
        sendToPage("conductorVinyl", vinyl)
        runSetupCheck(auto: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.push()
            self?.checkMeetingReminders()
        }
    }

    // MARK: snapshot

    private func push() {
        do {
            if store == nil { store = try Store() }
            let json = try Snapshot.json(store: store!, extra: ["calendar": calendar, "jira": jira, "prStates": prStates])
            web.evaluateJavaScript("window.conductorLive && window.conductorLive(\(json))")
        } catch {
            NSLog("Conductor snapshot failed: \(error)")
        }
    }

    private func refreshSlow() {
        refreshCalendar()
        refreshJira()
        refreshPRStates()
    }

    // MARK: calendar (macOS Calendar via EventKit)

    private func requestCalendar() {
        events.requestFullAccessToEvents { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshCalendar() }
        }
    }

    private static let joinLink = try! NSRegularExpression(
        pattern: #"https://[^\s"<>]*(meet\.google\.com|zoom\.us|teams\.microsoft\.com|webex\.com)[^\s"<>]*"#)

    private func refreshCalendar() {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else {
            calendar = ["status": status == .notDetermined ? "asking" : "denied", "events": []]
            return
        }
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let end = cal.date(byAdding: .day, value: 2, to: start)!
        let pred = events.predicateForEvents(withStart: start, end: end, calendars: nil)
        let list: [[String: Any]] = events.events(matching: pred)
            .filter { e in
                let me = e.attendees?.first(where: { $0.isCurrentUser })
                return me?.participantStatus != .declined && e.status != .canceled
            }
            .sorted { $0.startDate < $1.startDate }
            .map { e in
                var d: [String: Any] = [
                    "id": e.calendarItemIdentifier + "@\(e.startDate.timeIntervalSince1970)",
                    "title": e.title ?? "(no title)",
                    "start": e.startDate.timeIntervalSince1970,
                    "end": e.endDate.timeIntervalSince1970,
                    "allDay": e.isAllDay,
                    "calendar": e.calendar?.title ?? "",
                    "location": e.location ?? "",
                ]
                let hay = [e.url?.absoluteString, e.location, e.notes].compactMap { $0 }.joined(separator: " ")
                if let m = Self.joinLink.firstMatch(in: hay, range: NSRange(hay.startIndex..., in: hay)),
                   let r = Range(m.range, in: hay) { d["join"] = String(hay[r]) }
                else if let u = e.url, u.scheme == "https" { d["join"] = u.absoluteString }
                return d
            }
        let calendars = events.calendars(for: .event).count
        calendar = ["status": "ok", "events": list, "calendars": calendars]
        // Shared with `cond brief` and the conductor agent, which can't read Calendar themselves.
        if let data = try? JSONSerialization.data(withJSONObject: calendar) { try? data.write(to: Paths.calendarCache, options: .atomic) }
    }

    private func checkMeetingReminders() {
        guard let list = calendar["events"] as? [[String: Any]] else { return }
        let now = Date().timeIntervalSince1970
        for e in list where !(e["allDay"] as? Bool ?? false) {
            guard let id = e["id"] as? String, let start = e["start"] as? Double, !notified.contains(id) else { continue }
            let mins = (start - now) / 60
            if mins > 0 && mins <= 10 {
                notified.insert(id)
                let f = DateFormatter(); f.timeStyle = .short
                notify(title: e["title"] as? String ?? "Meeting",
                       body: "Starts at \(f.string(from: Date(timeIntervalSince1970: start))) · in \(Int(mins.rounded(.up))) min")
            }
        }
    }

    private func notify(title: String, body: String) {
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        var err: NSDictionary?
        NSAppleScript(source: "display notification \"\(esc(body))\" with title \"Conductor\" subtitle \"\(esc(title))\"")?
            .executeAndReturnError(&err)
    }

    // MARK: Jira (read-only REST)

    private func refreshJira() {
        guard let cfg = JiraConfig.load() else {
            jira = ["status": "nocreds", "issues": []]
            return
        }
        work.async { [weak self] in
            let result: [String: Any]
            do { result = ["status": "ok", "issues": try Jira.search(cfg), "fetchedAt": Date().timeIntervalSince1970, "site": cfg.site] }
            catch { result = ["status": "error", "message": "\(error)", "issues": (self?.jira["issues"] as? [Any]) ?? []] }
            DispatchQueue.main.async { self?.jira = result }
        }
    }

    // MARK: Releases (Jira fix versions, read-only)

    /// Send what we have now; refetch in the background when asked or when the cache is stale.
    private func sendReleases(force: Bool) {
        let stale = force || Releases.age(releases) > Releases.maxAge
        var now = releases ?? ["repos": [], "tickets": [:]]
        now["status"] = stale ? "loading" : "ok"
        if stale && !releasesFetching {
            releasesFetching = true
            let cfg = JiraConfig.load()
            work.async { [weak self] in
                var result: [String: Any]
                do { result = try Releases.refresh(cfg) }
                catch { result = (self?.releases ?? ["repos": [], "tickets": [:]]); result["status"] = "error"; result["message"] = "\(error)" }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.releasesFetching = false
                    if result["status"] as? String == "ok" { self.releases = result }
                    self.sendToPage("conductorReleases", result)
                }
            }
        }
        sendToPage("conductorReleases", now)
    }

    // MARK: PR / MR states (gh and glab CLIs)

    private var lastPRRefresh = Date.distantPast

    private func refreshPRStates() {
        guard let store, let snap = try? Snapshot.build(store: store), let prs = snap["prs"] as? [[String: Any]] else { return }
        let all = prs.compactMap { $0["url"] as? String }
        let urls = all.filter { $0.contains("github.com") }
        let mrs = all.filter { $0.contains("/-/merge_requests/") }
        guard !all.isEmpty else { return }
        let gh = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first { FileManager.default.isExecutableFile(atPath: $0) }
        let glab = ["/opt/homebrew/bin/glab", "/usr/local/bin/glab"].first { FileManager.default.isExecutableFile(atPath: $0) }
        lastPRRefresh = Date()
        work.async { [weak self] in
            var states: [String: [String: Any]] = [:]
            // GitLab MRs: `glab mr view <iid> -R <group/project>` (glab can't take the URL outside a checkout).
            for url in mrs {
                guard let glab, let u = URL(string: url), let host = u.host,
                      let r = u.path.range(of: "/-/merge_requests/") else { continue }
                let project = String(u.path[u.path.index(after: u.path.startIndex)..<r.lowerBound])
                let iid = u.path[r.upperBound...].split(separator: "/").first.map(String.init) ?? ""
                guard !project.isEmpty, Int(iid) != nil else { continue }
                let p = Process(); let out = Pipe()
                p.executableURL = URL(fileURLWithPath: glab)
                p.arguments = ["mr", "view", iid, "-R", project, "-F", "json"]
                var env = ProcessInfo.processInfo.environment
                if host != "gitlab.com" { env["GITLAB_HOST"] = host }
                p.environment = env
                p.currentDirectoryURL = Paths.root
                p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { continue }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let st = (obj["state"] as? String ?? "").lowercased()
                    states[url] = ["state": st == "merged" ? "MERGED" : st == "closed" ? "CLOSED" : st == "opened" ? "OPEN" : st.uppercased(),
                                   "isDraft": obj["draft"] as? Bool ?? false, "prTitle": obj["title"] as? String ?? "",
                                   "reviewDecision": ""]
                }
            }
            for url in urls {
                guard let gh else { break }
                let p = Process(); let out = Pipe()
                p.executableURL = URL(fileURLWithPath: gh)
                p.arguments = ["pr", "view", url, "--json", "state,isDraft,title,reviewDecision"]
                p.standardOutput = out; p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { continue }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    states[url] = ["state": obj["state"] as? String ?? "", "isDraft": obj["isDraft"] as? Bool ?? false,
                                   "prTitle": obj["title"] as? String ?? "", "reviewDecision": obj["reviewDecision"] as? String ?? ""]
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.prStates.merge(states) { $1 }
                // Shared with the hub daemon (review WIP limit) and `cond brief`.
                if let data = try? JSONSerialization.data(withJSONObject: self.prStates) { try? data.write(to: Paths.prStatesCache, options: .atomic) }
            }
        }
    }

    // MARK: Setup (first-run checklist; the checks live in ConductorCore/Setup.swift)

    private let setupQueue = DispatchQueue(label: "conductor.office.setup", attributes: .concurrent)
    private var setupItems: [Setup.Item] = []
    /// A login opened in Terminal: check again when the office comes back to the front.
    private var setupRecheckOnFocus = false

    private func sendSetup(_ items: [Setup.Item], auto: Bool = false, checking: Set<String> = []) {
        setupItems = items
        let cfg = JiraConfig.load()
        let site = (Setup.workspace()["jiraSite"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? cfg.flatMap { URL(string: $0.site)?.host } ?? ""
        let list: [[String: Any]] = Setup.order.compactMap { id in
            if checking.contains(id) { return ["id": id, "title": id == "workersJira" ? "Workers' Jira login" : id, "ok": false, "checking": true, "detail": "Checking (starts Claude Code for a few seconds)…", "fix": ""] }
            return items.first { $0.id == id }?.json
        }
        sendToPage("conductorSetup", ["items": list, "auto": auto, "jira": ["site": site, "email": cfg?.email ?? ""]])
    }

    /// Quick checks first, then the slow one (the workers' Jira login starts a headless Claude Code).
    private func runSetupCheck(auto: Bool = false) {
        setupQueue.async {
            let fast = Setup.check(skip: ["workersJira"])
            DispatchQueue.main.async { self.sendSetup(fast, auto: auto, checking: ["workersJira"]) }
            let slow = Setup.checkOne("workersJira")
            DispatchQueue.main.async {
                var all = self.setupItems.filter { $0.id != "workersJira" }
                all.append(slow)
                self.sendSetup(all, auto: auto)
            }
        }
    }

    private func setupAction(_ act: String, _ body: [String: Any]) {
        switch act {
        case "setupCheck": runSetupCheck()
        case "setupLogin":
            // Only a command from our own last check runs, never one sent by the page.
            guard let id = body["id"] as? String, let fix = setupItems.first(where: { $0.id == id })?.fix else { return }
            let note = id == "workersJira"
                ? "echo 'Conductor: type /mcp, choose jira, then Authenticate. When the browser says done, quit with Ctrl-C twice.'; "
                : "echo 'Conductor: when this finishes, go back to the office; it checks again by itself.'; "
            setupRecheckOnFocus = true
            runInTerminal(note + fix)
        case "setupJira":
            let site = body["site"] as? String ?? "", email = body["email"] as? String ?? "", token = body["token"] as? String ?? ""
            setupQueue.async {
                do {
                    let name = try Setup.connectJira(site: site, email: email, token: token)
                    DispatchQueue.main.async {
                        self.sendToPage("conductorSetupJira", ["ok": true, "name": name])
                        self.refreshJira()
                    }
                } catch {
                    DispatchQueue.main.async { self.sendToPage("conductorSetupJira", ["ok": false, "error": String(describing: error)]) }
                }
            }
        case "setupScan":
            setupQueue.async {
                let (s, u) = Setup.scanRepos()
                DispatchQueue.main.async { self.sendToPage("conductorSetupScan", ["suggestions": s, "unmatched": u]) }
            }
        case "setupPick":
            let key = (body["key"] as? String ?? "").uppercased().filter { $0.isLetter || $0.isNumber }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
            panel.message = key.isEmpty ? "Choose a repo folder" : "Choose the repo folder for \(key)"
            panel.prompt = "Choose"
            panel.beginSheetModal(for: window) { [weak self] resp in
                guard let self, resp == .OK, let url = panel.url else { return }
                self.setupQueue.async {
                    let info = Setup.inspect(url.path)
                    DispatchQueue.main.async {
                        guard let info else { self.toastPage("\(url.lastPathComponent) isn't a git repo."); return }
                        let project = key.isEmpty ? (info.keys.max { $0.value < $1.value }?.key ?? "") : key
                        guard !project.isEmpty else {
                            self.toastPage("No Jira tickets mentioned in \(url.lastPathComponent)'s branches or commits. Use “Choose its folder” next to a project instead.")
                            return
                        }
                        self.sendToPage("conductorSetupPicked", ["project": project, "path": info.path, "desc": info.desc,
                                                                 "targetBranch": info.targetBranch, "hits": info.keys[project] ?? 0])
                    }
                }
            }
        case "setupSaveRepos":
            let entries = (body["entries"] as? [[String: Any]] ?? []).map { $0.compactMapValues { $0 as? String } }
            setupQueue.async {
                do {
                    try Setup.saveRepos(entries)
                    DispatchQueue.main.async { self.sendToPage("conductorSetupSaved", entries.count) }
                } catch {
                    DispatchQueue.main.async { self.toastPage("Couldn't save the repos: \(error)") }
                }
            }
        case "setupSkills":
            // The user's skills and the current pick for each role, for the Skills picker.
            setupQueue.async {
                let list = Skills.available().map(\.json)
                let roles: [[String: Any]] = SkillRole.allCases.map {
                    ["id": $0.rawValue, "title": $0.title, "help": $0.help, "chosen": Skills.chosen($0),
                     "def": $0.defaultName, "optional": $0.optional]
                }
                DispatchQueue.main.async { self.sendToPage("conductorSetupSkills", ["roles": roles, "skills": list]) }
            }
        case "setupSaveSkills":
            let picks = (body["skills"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
            setupQueue.async {
                var errors: [String] = []
                for r in SkillRole.allCases {
                    guard let v = picks[r.rawValue] else { continue }
                    do { try Skills.set(r, v) } catch { errors.append("\(r.title): \(error)") }
                }
                DispatchQueue.main.async {
                    self.sendToPage("conductorSetupSkillsSaved", ["ok": errors.isEmpty, "error": errors.joined(separator: "\n")])
                    if errors.isEmpty { self.runSetupCheck() }
                }
            }
        default: break
        }
    }

    // MARK: Vinyl 33⅓ turntable

    private func watchVinyl() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.tohjingwei.vinyl33.nowPlaying"), object: nil, queue: .main
        ) { [weak self] note in
            let u = note.userInfo ?? [:]
            self?.setVinyl(["running": true, "playing": u["playing"] as? Bool ?? false,
                            "title": u["title"] as? String ?? "", "artist": u["artist"] as? String ?? ""])
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard Self.isVinyl(note) else { return }
            self?.setVinyl(["running": true, "playing": false, "title": "", "artist": ""])
        }
        ws.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard Self.isVinyl(note) else { return }
            self?.setVinyl(["running": false, "playing": false, "title": "", "artist": ""])
        }
        // Already playing when the office opens: ask it to say what.
        if !NSRunningApplication.runningApplications(withBundleIdentifier: Self.vinylID).isEmpty {
            vinyl["running"] = true
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.tohjingwei.vinyl33.ping"), object: nil, userInfo: nil, deliverImmediately: true)
        }
    }

    private static func isVinyl(_ note: Notification) -> Bool {
        (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == vinylID
    }

    private func setVinyl(_ v: [String: Any]) {
        vinyl = v
        sendToPage("conductorVinyl", v)
    }

    /// Where to get Vinyl 33⅓ when it isn't installed.
    private static let vinylRepo = URL(string: "https://github.com/CodeSeeker10065/vinyl33")!

    /// Bring Vinyl 33⅓ to the front (opening its window), or launch it; not installed → open its repo to get it.
    private func openVinyl() {
        let fallback = URL(fileURLWithPath: NSHomeDirectory() + "/Documents/Vinyl33/build/Vinyl 33⅓.app")
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.vinylID)
                ?? (FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil) else {
            sendToPage("conductorToast", "Vinyl 33⅓ isn't installed. Opening its page so you can get it.")
            NSWorkspace.shared.open(Self.vinylRepo)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, err in
            if err != nil { DispatchQueue.main.async { self.sendToPage("conductorToast", "Couldn't open Vinyl 33⅓.") } }
        }
    }

    // MARK: page → app

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let act = body["act"] as? String else { return }
        let key = (body["key"] as? String ?? "").filter { $0.isLetter || $0.isNumber || $0 == "-" }
        switch act {
        case "watch": runInTerminal("'\(condPath)' watch \(key)")
        case "open": runInTerminal("'\(condPath)' open \(key)")
        case "why": runInTerminal("'\(condPath)' why \(key)")
        case "status": runInTerminal("'\(condPath)' status")
        case "report": runInTerminal("'\(condPath)' report \(key)")
        case "conductor": openConductor(thread: ConductorChat.clean(body["thread"] as? String))
        case "refresh": refreshSlow()
        case "releasesGet": sendReleases(force: false)
        case "releasesRefresh": sendReleases(force: true)
        case "chatSend":
            let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { chat.send(text, thread: body["thread"] as? String, nonce: body["nonce"] as? String) }
        case "chatArtifact":
            // Claude Code only gives the Artifact tool to interactive sessions, so artifact questions continue the
            // SAME thread in a Terminal tab (with the read-only artifact guard). A new chat gets its id here.
            let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let id = ConductorChat.clean(body["thread"] as? String) ?? ConductorChat.newId()
            if chat.isBusy(id) { toastPage("This chat is still answering in the office. Wait for it, then send the link."); return }
            sendToPage("conductorChat", ["kind": "handoff", "thread": id, "nonce": body["nonce"] as? String ?? ""])
            openConductor(prompt: text, thread: id)
        case "chatStop": chat.stop(body["thread"] as? String)
        case "chatHistory": sendHistory(body["thread"] as? String)
        case "chatThreads": sendThreads()
        case "chatNew": break   // the page just clears its view; the next message creates the thread
        case "reportGet":
            // The inbox reader: full report + what was asked; opening it marks it read.
            if store == nil { store = try? Store() }
            guard let store, let t = try? store.ticket(key), t.isJob else { toastPage("\(key) isn't a job."); return }
            let text = (try? String(contentsOf: Paths.report(key), encoding: .utf8)) ?? "_No report file yet._"
            let input = (try? String(contentsOf: Paths.jobInput(key), encoding: .utf8)) ?? ""
            try? store.setInbox([key], unread: false)
            let short = ReportSummary.load(key)
            var payload: [String: Any] = ["key": key, "title": t.title ?? key, "recipe": t.recipe ?? "job",
                                          "text": text, "input": String(input.prefix(6000))]
            if let short { payload["short"] = short }
            // Reports from before summaries existed (or whose summary failed): make the short version once, then resend.
            let wants = short == nil && text.count >= 700 && FileManager.default.fileExists(atPath: Paths.report(key).path)
            if wants { payload["shortPending"] = true }
            sendToPage("conductorReport", payload)
            if wants && !summarizing.contains(key) {
                summarizing.insert(key)
                summaryQueue.async { [weak self] in
                    let made = ReportSummary.ensure(key)
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.summarizing.remove(key)
                        payload["shortPending"] = nil
                        if let made { payload["short"] = made } else { payload["shortFailed"] = true }
                        self.sendToPage("conductorReport", payload)
                    }
                }
            }
        case "inboxSet":
            // Inbox management from the page: mark read/unread, archive/restore one or many finished jobs.
            if store == nil { store = try? Store() }
            let keys = (body["keys"] as? [String] ?? []).filter { $0.range(of: #"^[A-Z][A-Z0-9]+-[0-9]+$"#, options: .regularExpression) != nil }
            guard let store, !keys.isEmpty else { return }
            _ = try? store.setInbox(keys, unread: body["unread"] as? Bool, archived: body["archived"] as? Bool)
            push()
        case "reportFile":
            let url = Paths.report(key)
            if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
            else { toastPage("\(key) has no report file.") }
        case "reportChat":
            if store == nil { store = try? Store() }
            guard let store, let t = try? store.ticket(key), t.isJob else { toastPage("\(key) isn't a job."); return }
            sendToPage("conductorChatOpen", ["thread": chat.openReportChat(t)])
        case "chatRename":
            chat.rename(body["thread"] as? String, to: body["title"] as? String ?? "")
            sendThreads()
        case "chatClear":
            let (cleared, skipped) = chat.clear(body["threads"] as? [String] ?? [])
            sendThreads()
            var msg = "Cleared \(cleared) chat\(cleared == 1 ? "" : "s") (kept in ~/.conductor/conductor-archive)."
            if skipped > 0 { msg += " Skipped \(skipped) still answering." }
            toastPage(msg)
        case "chatWorker":
            // A worker waiting on the user (or failed): open its own chat; the conductor summarises and relays the reply.
            if store == nil { store = try? Store() }
            guard let store, let t = try? store.ticket(key) else { toastPage("Couldn't find \(key) in the hub."); return }
            guard t.stage.isWaitingOnYou else { toastPage("\(key) isn't waiting on you right now."); return }
            sendToPage("conductorChatOpen", ["thread": chat.openWorkerChat(t)])
        case "noteAdd":
            let text = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let store else { return }
            try? store.addNote(String(text.prefix(500)))
            try? store.append("note", "info", "To-do added: \(StreamParser.oneLine(text, 80))")
            push()
        case "noteDone":
            guard let id = body["id"] as? Int, let store else { return }
            _ = try? store.doneNote(id)
            push()
        case "notebookLoad":
            let text = (try? String(contentsOf: Paths.notebook, encoding: .utf8)) ?? ""
            if let data = try? JSONSerialization.data(withJSONObject: [text]), let js = String(data: data, encoding: .utf8) {
                web.evaluateJavaScript("window.conductorNotebook && window.conductorNotebook(\(js)[0])")
            }
        case "notebookSave":
            let text = body["text"] as? String ?? ""
            try? FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: Paths.notebook, options: .atomic)
        case "stop":
            // The worker card's Stop (after the page asked "Stop KEY?"): same as `cond stop KEY`.
            guard key.range(of: #"^[A-Z][A-Z0-9]+-[0-9]+$"#, options: .regularExpression) != nil else { return }
            runCond(["stop", key], failPrefix: "Couldn't stop \(key)")
        case "dismiss":
            // The worker card's Dismiss: file a done/failed/stopped worker away so its desk empties. Nothing is deleted.
            if store == nil { store = try? Store() }
            guard let store else { return }
            if (try? store.dismiss(key)) != true { toastPage("\(key) is still running, so it wasn't dismissed.") }
            push()
        case "run":
            // Drag-and-drop from the Jira popup: start a worker now (same as `cond run KEY`).
            guard key.range(of: #"^[A-Z][A-Z0-9]+-[0-9]+$"#, options: .regularExpression) != nil else { return }
            runCond(["run", key], failPrefix: "Couldn't start \(key)")
        case "reviewPr":
            // "Review a PR" on the reviewer's desk: run the /pr-review skill as a job (same as `cond review URL`).
            let url = (body["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard Recipe.isPrURL(url), url.hasPrefix("https://"), !url.contains(" ") else {
                toastPage("That doesn't look like a PR or MR link."); return
            }
            var args = ["review", url]
            if let t = body["ticket"] as? String, t.range(of: #"^[A-Z][A-Z0-9]+-[0-9]+$"#, options: .regularExpression) != nil { args.append(t) }
            if body["post"] as? Bool == false { args.append("--dry-run") }
            runCond(args, failPrefix: "Couldn't start the review", showOutput: true)
        case "maintOff":
            Maintenance.stop()
            push()
        case "calendarSettings":
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") { NSWorkspace.shared.open(u) }
        case "vinyl": openVinyl()
        case "setupCheck", "setupLogin", "setupJira", "setupScan", "setupPick", "setupSaveRepos", "setupSkills", "setupSaveSkills":
            setupAction(act, body)
        case "url":
            if let s = body["url"] as? String, let u = URL(string: s), u.scheme == "https" { NSWorkspace.shared.open(u) }
        case "log":
            let line = "\(Date()) \(body["text"] as? String ?? "")\n"
            let url = Paths.root.appendingPathComponent("office.log")
            if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(Data(line.utf8)); try? fh.close() }
            else { try? line.write(to: url, atomically: true, encoding: .utf8) }
        case "copy":
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(body["text"] as? String ?? "", forType: .string)
        default: break
        }
    }

    private func toastPage(_ msg: String) {
        if let data = try? JSONSerialization.data(withJSONObject: [msg]), let js = String(data: data, encoding: .utf8) {
            web.evaluateJavaScript("window.conductorToast && window.conductorToast(\(js)[0])")
        }
    }

    /// Run `cond <args>` in the background; toast its error (or, with showOutput, its first lines) when it ends.
    private func runCond(_ args: [String], failPrefix: String, showOutput: Bool = false) {
        let p = Process(); let out = Pipe()
        p.executableURL = URL(fileURLWithPath: condPath)
        p.arguments = args
        // Use the shell environment saved by build-app.sh (PATH to claude, Jira vars); an app opened from Finder has a bare PATH.
        var env = ProcessInfo.processInfo.environment
        if let data = try? Data(contentsOf: Paths.root.appendingPathComponent("env.json")),
           let saved = try? JSONSerialization.jsonObject(with: data) as? [String: String] { env.merge(saved) { _, new in new } }
        p.environment = env
        p.standardOutput = out; p.standardError = out
        p.terminationHandler = { [weak self] proc in
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.push()
                let clean = text.replacingOccurrences(of: #"\u001B\[[0-9;]*m"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if proc.terminationStatus != 0 {
                    self.toastPage("\(failPrefix): " + String(clean.prefix(200)))
                } else if showOutput {
                    let lines = clean.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ●")) }
                    self.toastPage(lines.prefix(3).joined(separator: " · "))
                }
            }
        }
        do { try p.run() } catch {
            web.evaluateJavaScript("window.conductorToast && window.conductorToast('Couldn\\'t run cond.')")
        }
    }

    /// Bring a conductor chat's Terminal tab to the front; open one only if none is running for it.
    /// `thread`: continue that conversation (or start it with that id); nil: the launcher's chat picker.
    /// With a prompt: a new tab starts with that message; an already-open tab gets it on the clipboard
    /// (typing into a running session could collide with what's on screen).
    private func openConductor(prompt: String? = nil, thread: String? = nil) {
        let launcher = Paths.home.appendingPathComponent(".local/bin/conductor").path
        guard FileManager.default.isExecutableFile(atPath: launcher) else { runInTerminal("'\(condPath)' status"); return }
        var command = "'\(launcher)'"
        let tabTitle = thread.map { "Conductor · \($0.prefix(8))" } ?? "Conductor"
        if let thread { command += ConductorChat.exists(thread) ? " --resume \(thread)" : " --session-id \(thread)" }
        if let prompt {
            // Pass the message through a file so quotes and newlines survive the shell and AppleScript.
            let file = ConductorChat.dir.appendingPathComponent("pending-prompt.txt")
            try? FileManager.default.createDirectory(at: ConductorChat.dir, withIntermediateDirectories: true)
            try? (prompt.hasPrefix("-") ? " " + prompt : prompt).write(to: file, atomically: true, encoding: .utf8)
            command += " \"$(cat '\(file.path)')\""
        }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let src = """
        tell application "Terminal"
            set found to false
            repeat with w in windows
                repeat with t in tabs of w
                    try
                        if custom title of t is "\(tabTitle)" and busy of t then
                            set selected of t to true
                            set index of w to 1
                            set found to true
                            exit repeat
                        end if
                    end try
                end repeat
                if found then exit repeat
            end repeat
            if not found then
                set t to do script "\(escaped)"
                set custom title of t to "\(tabTitle)"
                set title displays custom title of t to true
            end if
            activate
            return found
        end tell
        """
        var err: NSDictionary?
        let result = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { NSLog("Conductor: open conductor failed: \(err)"); toastPage("Couldn't open the Conductor Terminal chat."); return }
        if let prompt, result?.booleanValue == true {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(prompt, forType: .string)
            toastPage("The Conductor Terminal chat is already open. Your message is on the clipboard: paste it there (⌘V) and press Enter.")
        }
    }

    private func runInTerminal(_ command: String) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let src = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { NSLog("Terminal script failed: \(err)") }
    }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Conductor Office", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Reload", action: #selector(reload), keyEquivalent: "r").target = self
        view.addItem(withTitle: "Refresh Calendar, Jira and PRs", action: #selector(refreshNow), keyEquivalent: "R").target = self
        viewItem.submenu = view
        NSApp.mainMenu = main
    }

    @objc private func reload() { web.reload() }
    @objc private func refreshNow() { refreshSlow() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
