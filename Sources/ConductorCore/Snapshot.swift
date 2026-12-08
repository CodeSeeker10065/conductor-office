import Foundation

/// The JSON the office app hands to the page every second.
public enum Snapshot {
    public static func build(store: Store) throws -> [String: Any] {
        let now = Date().timeIntervalSince1970
        let startOfDay = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        let all = try store.tickets()
        // Show everything that is still open, plus what finished today; dismissed (archived) ones are off the floor.
        let visible = all.filter { !$0.archived && $0.stage != .stopped && ($0.stage != .done || $0.updatedAt >= startOfDay) }

        let tickets: [[String: Any]] = visible.map { t in
            let end = t.stage.isRunning ? now : t.updatedAt
            var d: [String: Any] = [
                "key": t.key, "title": t.title ?? t.key, "repo": t.repo ?? "—",
                "stage": t.stage.rawValue, "note": t.note ?? "", "question": t.question ?? "",
                "elapsed": max(0, end - t.startedAt), "rounds": t.rounds, "tokens": t.tokens, "cost": t.cost,
                "updatedAt": t.updatedAt, "kind": t.kind, "recipe": t.recipe ?? "", "priority": t.priority,
            ]
            if let pr = t.prUrl {
                d["pr"] = pr
                if let n = pr.split(separator: "/").last.flatMap({ Int($0) }) { d["prNumber"] = n }
            }
            return d
        }

        let today = all.filter { $0.updatedAt >= startOfDay }
        let totals: [String: Any] = [
            "tokens": today.reduce(0) { $0 + $1.tokens },
            "cost": today.reduce(0.0) { $0 + $1.cost },
            "shipped": all.filter { $0.stage == .done && $0.updatedAt >= startOfDay }.count,
        ]

        let events: [[String: Any]] = try store.events(limit: 9).reversed().map {
            ["ts": $0.ts, "key": $0.key, "kind": $0.kind, "text": $0.text]
        }
        let finished = all.filter { $0.isJob && $0.stage == .done }.sorted { $0.updatedAt < $1.updatedAt }
        // The full report is fetched on demand (reportGet); the list only needs a snippet for search.
        let inbox: [[String: Any]] = finished.filter { !$0.archived }.suffix(100)
            .map { j in
                let report = (try? String(contentsOf: Paths.report(j.key), encoding: .utf8)) ?? ""
                return ["key": j.key, "title": j.title ?? j.key, "summary": j.note ?? "", "unread": j.unread,
                        "report": String(report.prefix(600)), "doneAt": j.updatedAt]
            }
        let inboxArchived: [[String: Any]] = finished.filter { $0.archived }.suffix(100)
            .map { ["key": $0.key, "title": $0.title ?? $0.key, "summary": $0.note ?? "", "doneAt": $0.updatedAt] }
        let notes: [[String: Any]] = (try store.notes()).map { ["id": $0.id, "text": $0.text, "ts": $0.ts] }
        let hub: [String: Any] = [
            "daemon": Paths.daemonAlive, "auto": store.get(.auto), "concurrency": store.getInt(.concurrency),
            "pausedUntil": store.getDouble(.pausedUntil),
        ]

        // PRs whose worker finished (review loop came back clean) in the last 7 days.
        let prs: [[String: Any]] = all
            .filter { !$0.isJob && $0.stage == .done && $0.prUrl != nil && now - $0.updatedAt < 7 * 86400 }
            .sorted { $0.updatedAt < $1.updatedAt }
            .map { t in
                var d: [String: Any] = ["key": t.key, "title": t.title ?? t.key, "url": t.prUrl!, "doneAt": t.updatedAt,
                                        "rounds": t.rounds]
                if let n = t.prUrl!.split(separator: "/").last.flatMap({ Int($0) }) { d["number"] = n }
                return d
            }
        var snap: [String: Any] = ["tickets": tickets, "totals": totals, "events": events, "prs": prs, "inbox": inbox, "inboxArchived": inboxArchived,
                                   "notes": notes, "hub": hub, "now": now]
        // Someone is changing the hub itself: the office sends in the technician.
        if let m = Maintenance.current(now: now) { snap["maint"] = m }
        return snap
    }

    public static func json(store: Store, extra: [String: Any] = [:]) throws -> String {
        var snap = try build(store: store)
        for (k, v) in extra { snap[k] = v }
        if var prs = snap["prs"] as? [[String: Any]], let states = extra["prStates"] as? [String: [String: Any]] {
            for i in prs.indices { if let s = states[prs[i]["url"] as? String ?? ""] { prs[i].merge(s) { $1 } } }
            // Merged or closed PRs/MRs leave the shipped board and the reviewer's stack: nothing left to do on them.
            snap["prs"] = prs.filter { !["MERGED", "CLOSED"].contains(($0["state"] as? String ?? "").uppercased()) }
        }
        snap["prStates"] = nil
        let data = try JSONSerialization.data(withJSONObject: snap, options: [])
        return String(decoding: data, as: UTF8.self)
    }
}
