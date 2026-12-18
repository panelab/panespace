import Foundation

/// One row of the window switcher.
public struct SwitcherEntry: Equatable {
    public let id: WindowID
    public let app: String
    public let bundleID: String
    public let pid: pid_t
    public let title: String
    /// nil = in the scratchpad.
    public let workspace: String?
    public let isFloating: Bool
    /// Minimized, or its app hidden: out of the layout until it's picked.
    public let isAway: Bool
    /// In macOS full screen, on its own Space: picking it goes there.
    public let isFullScreen: Bool

    public init(id: WindowID, app: String, bundleID: String, pid: pid_t, title: String, workspace: String?,
                isFloating: Bool, isAway: Bool = false, isFullScreen: Bool = false) {
        (self.id, self.app, self.bundleID, self.pid, self.title) = (id, app, bundleID, pid, title)
        (self.workspace, self.isFloating, self.isAway, self.isFullScreen) = (workspace, isFloating, isAway, isFullScreen)
    }
}

extension Model {
    /// Every window, most useful first: the focused workspace's (most recent first), then the other shown
    /// workspaces', then the hidden ones in workspace order, then the scratchpad. The window already focused
    /// goes last, so Return on the first row always goes somewhere.
    public func switcherEntries() -> [SwitcherEntry] {
        func entry(_ w: WindowNode, _ ws: Workspace?) -> SwitcherEntry {
            SwitcherEntry(id: w.id, app: w.info.app, bundleID: w.info.bundleID, pid: w.info.pid, title: w.info.title,
                          workspace: ws.map(label), isFloating: w.isFloating)
        }
        func ordered(_ ws: Workspace) -> [WindowNode] {
            let recent = Set(ws.mru.map(\.id))
            return ws.mru + ws.allWindows.filter { !recent.contains($0.id) }
        }
        let orderedSpaces = sortedWorkspaces
        let shown = orderedSpaces.filter { isVisible($0) && $0 !== focusedWorkspace }
        let hidden = orderedSpaces.filter { !isVisible($0) }
        var out = ([focusedWorkspace] + shown + hidden).flatMap { ws in ordered(ws).map { entry($0, ws) } }
        out += scratchpad.filter { $0.workspace == nil }.map { entry($0, nil) }
        if let f = focusedWindow, let i = out.firstIndex(where: { $0.id == f.id }) { out.append(out.remove(at: i)) }
        return out
    }
}

/// Fuzzy matching for the switcher, VS Code style: the query's characters in order, anywhere in the text.
/// Higher scores for runs of consecutive characters, word starts and the app name; nil when it doesn't match.
public enum Fuzzy {
    /// Prepare each title once per open panel, then reuse it across keystrokes.
    public struct Index {
        private var rows: [Row]

        public init(_ entries: [SwitcherEntry]) { rows = entries.map(Row.init) }

        /// Preserve the new recency order and only normalize new or changed rows.
        @discardableResult
        public mutating func update(_ entries: [SwitcherEntry]) -> Bool {
            if rows.elementsEqual(entries, by: { $0.entry == $1 }) { return false }
            var existing: [WindowID: Row] = [:]
            for row in rows { existing[row.entry.id] = row }
            rows = entries.map { entry in
                if let row = existing[entry.id], row.entry == entry { return row }
                return Row(entry)
            }
            return true
        }

        public func filter(_ query: String) -> [SwitcherEntry] {
            let q = query.lowercased().filter { !$0.isWhitespace }
            if q.isEmpty { return rows.map(\.entry) }
            // Swift's stable sort preserves recency when scores tie.
            return rows.compactMap { row in row.score(q).map { (row.entry, $0) } }
                .sorted { $0.1 > $1.1 }.map(\.0)
        }
    }

    private struct Row {
        let entry: SwitcherEntry
        let app, title, workspace, combined: [Character]

        init(_ entry: SwitcherEntry) {
            self.entry = entry
            app = Array(entry.app.lowercased())
            title = Array(entry.title.lowercased())
            combined = app + [" "] + title
            workspace = Array((entry.workspace ?? "").lowercased())
        }

        func score(_ q: String) -> Int? {
            let appMatch = Fuzzy.score(q, in: app)
            var best = appMatch.map { $0 * 3 / 2 + 20 }
            func consider(_ value: Int?) {
                if let value, value > (best ?? Int.min) { best = value }
            }
            consider(Fuzzy.score(q, in: title))
            // A match entirely in the app has the same prefix score in the combined
            // string and a larger length penalty. Only a cross-field match can improve it.
            // If the first character is absent from the app, the title alone
            // already scores at least as highly as the same match after a space.
            if let first = q.first, app.contains(first), (appMatch == nil || (appMatch ?? 0) < -40) {
                consider(Fuzzy.score(q, in: combined))
            }
            if Fuzzy.score(q, in: workspace) != nil ||
                (q.hasPrefix("ws") && !workspace.isEmpty && q.dropFirst(2).elementsEqual(workspace)) {
                consider(30)
            }
            return best
        }
    }

    public static func score(_ query: String, _ e: SwitcherEntry) -> Int? {
        let q = query.lowercased().filter { !$0.isWhitespace }
        return q.isEmpty ? 0 : Row(e).score(q)
    }

    private static func score(_ q: String, in t: [Character]) -> Int? {
        var score = 0, ti = 0, run = 0
        for c in q {
            while ti < t.count && t[ti] != c { ti += 1; run = 0 }
            guard ti < t.count else { return nil }
            let before: Character = ti == 0 ? " " : t[ti - 1]
            run += 1
            let wordStart = !(before.isLetter || before.isNumber)
            score += 1 + (run > 1 ? 5 * run : 0) + (wordStart ? 8 : 0) + (ti == 0 ? 10 : 0)
            ti += 1
        }
        return score - t.count / 8
    }

    public static func filter(_ query: String, _ entries: [SwitcherEntry]) -> [SwitcherEntry] {
        Index(entries).filter(query)
    }
}
