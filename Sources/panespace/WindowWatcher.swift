import AppKit

final class WindowWatcher {
    /// On-screen normal windows → their app, as of the last look.
    private var serverWindows: [CGWindowID: pid_t] = [:]

    /// Diffs the window server's on-screen list (one local call, no app is asked) and scans just the apps
    /// whose windows came or went. Catches windows that never announce themselves, and tab switches.
    private let queue = DispatchQueue(label: "panespace.window-watch", qos: .utility)
    private var busy = false

    func poll(_ deliver: @escaping (Set<pid_t>, Set<pid_t>) -> Void) {
        guard !busy else { return }
        busy = true
        queue.async { [self] in
            let result = changes()
            DispatchQueue.main.async {
                self.busy = false
                deliver(result.0, result.1)
            }
        }
    }

    private func changes() -> (Set<pid_t>, Set<pid_t>) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [NSDictionary] else { return ([], []) }
        let me = getpid()
        var now: [CGWindowID: pid_t] = [:]
        now.reserveCapacity(serverWindows.count)
        var above: [CGRect] = []  // normal windows in front of the one being looked at
        var buried = Set<pid_t>()
        if !promptRaises.isEmpty {
            let visible = Set(list.compactMap { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) })
            promptRaises = promptRaises.filter { visible.contains($0.key) }
        }
        for d in list where d[kCGWindowLayer as String] as? Int == 0 {
            guard let n = d[kCGWindowNumber as String] as? Int, let p = d[kCGWindowOwnerPID as String] as? Int,
                  pid_t(p) != me else { continue }
            now[CGWindowID(n)] = pid_t(p)
            let r = (d[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
            if let owner = d[kCGWindowOwnerName as String] as? String, Self.systemPrompts.contains(owner),
               above.contains(where: { $0.intersects(r) }), promptRaises[CGWindowID(n), default: 0] < 3 {
                // A few times at most: if the user keeps working over it, stop pulling focus away from them.
                promptRaises[CGWindowID(n), default: 0] += 1
                buried.insert(pid_t(p))
            }
            above.append(r)
        }
        // A macOS prompt (Accessibility, keychain, password, "downloaded from the internet") comes from a
        // background process Panespace doesn't tile, on the same layer as apps: a tile raised after it covers it,
        // and the user can't answer it. Bring it back in front.

        guard now != serverWindows else { return ([], buried) }
        var changed = Set<pid_t>()
        for (id, p) in now where serverWindows[id] != p { changed.insert(p) }
        for (id, p) in serverWindows where now[id] != p { changed.insert(p) }
        serverWindows = now
        return (changed, buried)
    }

    /// Background processes whose windows are system prompts the user must answer.
    static let systemPrompts: Set<String> = [
        "universalAccessAuthWarn", "UserNotificationCenter", "SecurityAgent", "CoreServicesUIAgent", "coreautha",
        "CoreLocationAgent", "AuthenticationServicesAgent", "tccd",
    ]

    private var promptRaises: [CGWindowID: Int] = [:]
}
