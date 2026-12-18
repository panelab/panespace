import AppKit
import PanespaceCore

/// One AXObserver per app process. Created off the main thread (talking to a launching app can block);
/// its callbacks are delivered on the main run loop.
final class AppTracker {
    let app: NSRunningApplication
    let pid: pid_t
    let element: AXUIElement
    private let observer: AXObserver
    private let lock = NSLock()
    private var watched = Set<CGWindowID>()

    init?(_ app: NSRunningApplication, refcon: UnsafeMutableRawPointer) {
        self.app = app
        pid = app.processIdentifier
        element = .app(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var obs: AXObserver?
        guard AXObserverCreate(pid, axCallback, &obs) == .success, let obs else { return nil }
        observer = obs
        var ok = false
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification,
                  kAXApplicationHiddenNotification, kAXApplicationShownNotification] {
            ok = AXObserverAddNotification(obs, element, n as CFString, refcon) == .success || ok
        }
        guard ok else { return nil }  // app not ready for AX yet; retried on the next sync
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
    }

    func watch(_ w: AXUIElement, id: CGWindowID, refcon: UnsafeMutableRawPointer) {
        guard lock.withLock({ watched.insert(id).inserted }) else { return }
        for n in [kAXUIElementDestroyedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification,
                  kAXWindowMiniaturizedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(observer, w, n as CFString, refcon)
        }
    }

    /// The window with this ID is now a different Accessibility element (the ID went to a new window, or the app
    /// rebuilt its Accessibility tree): notifications registered on the old element would never come again.
    func rewatch(_ w: AXUIElement, id: CGWindowID, refcon: UnsafeMutableRawPointer) {
        unwatch(id)
        watch(w, id: id, refcon: refcon)
    }

    func unwatch(_ id: CGWindowID) { lock.withLock { _ = watched.remove(id) } }

    deinit { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
}

private func axCallback(_: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue().handleAX(element, notification as String)
}

struct SyncResult {
    var seen: [WindowID: Seen] = [:]
    var minimized = Set<WindowID>()
    /// In macOS full screen (on their own Space).
    var fullscreen = Set<WindowID>()
    /// Minimized windows not seen before (minimized before Panespace started): listed in the switcher.
    var minimizedNew: [WindowID: (el: AXUIElement, info: WindowInfo)] = [:]
    var hiddenPids = Set<pid_t>()
    var failedPids = Set<pid_t>()  // app didn't answer: keep its windows as they are
    /// Apps that answered with no windows at all.
    var emptyPids = Set<pid_t>()
    var goneApps = Set<pid_t>()
    /// Apps whose Accessibility observer couldn't be set up (not answering yet, or never).
    var trackerFailed = Set<pid_t>()
    /// Candidates that turned out to be background-only or already quitting.
    var backgroundOnly = Set<pid_t>()
    var server: [WindowID: Bool]?  // window → on screen; nil when the window server didn't answer
    var newTrackers: [pid_t: AppTracker] = [:]
    /// Background native tab → the selected tab of its group, shown in its place.
    var tabs: [WindowID: WindowID] = [:]
    /// New windows listed but not on screen yet → their app.
    var offscreen: [WindowID: pid_t] = [:]
    /// Managed windows that rose above normal windows (a call turned into an always-on-top overlay): out of the layout.
    var lifted = Set<WindowID>()
    var replaced = Set<WindowID>()
    /// Known windows whose Accessibility element changed, with their current title.
    var rebound: [WindowID: String] = [:]
}

struct Seen {
    let el: AXUIElement
    let pid: pid_t
    let info: WindowInfo?  // nil for windows the model already knew when the scan started
    let kind: WindowKind
    var frame: CGRect? = nil  // new windows only, read here so the main thread never asks the app
}

/// Immutable input captured on main. Only the merged result crosses back into the layout.
struct WindowScan {
    let candidates: [NSRunningApplication]
    let existing: [pid_t: AppTracker]
    /// Apps that recently failed to set up an observer: not asked again until their backoff ends.
    let backingOff: Set<pid_t>
    let goneApps: Set<pid_t>
    let managed: [WindowID: Bool]
    /// The element each managed window had at the last scan.
    let elements: [WindowID: AXUIElement]
    let previousOwners: [WindowID: pid_t]
    let previousAway: Set<WindowID>
    let fullscreenIDs: Set<WindowID>
    let offscreenMeansHidden: Bool
    let refcon: UnsafeMutableRawPointer
    let metrics: Stats

    func run() -> SyncResult {
        // An empty snapshot means the window server isn't answering (e.g. after wake); don't drop everything.
        let snapshotStart = CACurrentMediaTime()
        let server = windowServerSnapshot()
        metrics.record("snapshot", since: snapshotStart)
        let lock = NSLock()
        var result = SyncResult()
        let replaced = Set(previousOwners.compactMap { id, pid -> WindowID? in
            guard let owner = server[id]?.owner, owner != pid else { return nil }
            return id
        })
        result.replaced = replaced
        let known = replaced.isEmpty ? managed : managed.filter { !replaced.contains($0.key) }
        let knownAway = previousAway.subtracting(replaced)
        result.goneApps = goneApps
        result.server = server.isEmpty ? nil : server.mapValues(\.onscreen)
        // Read here, not on main: each can be a LaunchServices round trip.
        var candidates: [NSRunningApplication] = []
        for app in self.candidates {
            if app.activationPolicy == .regular && !app.isTerminated { candidates.append(app); continue }
            let pid = app.processIdentifier
            result.backgroundOnly.insert(pid)
            // Was regular (it had a tracker or windows): its windows are gone as if it quit.
            if existing[pid] != nil || previousOwners.values.contains(pid) { result.goneApps.insert(pid) }
        }
        DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
            let scanStart = CACurrentMediaTime()
            let app = candidates[i]
            defer { metrics.appScan(app.localizedName ?? app.bundleIdentifier ?? "pid \(app.processIdentifier)", since: scanStart) }
            let pid = app.processIdentifier
            if app.isHidden {
                lock.withLock { _ = result.hiddenPids.insert(pid) }
                return
            }
            // Setting up an observer on an app that doesn't answer costs a timeout per notification.
            if existing[pid] == nil, backingOff.contains(pid) {
                lock.withLock { _ = result.failedPids.insert(pid) }
                return
            }
            guard let t = existing[pid] ?? AppTracker(app, refcon: refcon) else {
                lock.withLock { _ = result.failedPids.insert(pid); _ = result.trackerFailed.insert(pid) }
                return
            }
            guard let windows = t.element.windowsIfAvailable else {
                lock.withLock { _ = result.failedPids.insert(pid) }
                return
            }
            if windows.isEmpty { lock.withLock { _ = result.emptyPids.insert(pid) } }
            let name = app.localizedName ?? ""
            let bundle = app.bundleIdentifier ?? ""
            var local: [WindowID: Seen] = [:]
            var localMinimized: [WindowID] = []
            var localFullscreen: [WindowID] = []
            var localMinimizedNew: [WindowID: (el: AXUIElement, info: WindowInfo)] = [:]
            var listed: [(el: AXUIElement, id: WindowID)] = []
            var localLifted: [WindowID] = []
            var localRebound: [WindowID: String] = [:]
            for w in windows {
                guard let id = w.windowID, server.isEmpty || server[id] != nil else { continue }
                // Some apps restore their windows (after a reboot, say) still flagged minimized while plainly on
                // screen: the window server has the last word, or they'd sit untiled over everything.
                // Only for windows not yet in the layout: one being minimized is still on screen for the length
                // of the animation, and must leave the layout right away.
                if let owner = server[id]?.owner, owner != pid { continue }
                // One timeout is enough. Keep this app's last complete state instead of
                // treating the unqueried windows as closed or retrying each attribute.
                AXUIElementSetMessagingTimeout(w, 0.15)
                guard let state = w.scanState else {
                    lock.withLock { _ = result.failedPids.insert(pid) }
                    return
                }
                let minimized = state.minimized && (known[id] != nil || server[id]?.onscreen != true)
                if !minimized, state.fullscreen || (fullscreenIDs.contains(id) && !replaced.contains(id)) {
                    localFullscreen.append(id)
                    continue
                }
                // Exclude overlays before tab matching. A same-sized overlay must never inherit a tile.
                if state.overlay || (server[id]?.layer ?? 0) != 0 {
                    if known[id] != nil || knownAway.contains(id) { localLifted.append(id) }
                    continue
                }
                if minimized {
                    localMinimized.append(id)
                    if known[id] == nil, !knownAway.contains(id) {
                        localMinimizedNew[id] = (w, WindowInfo(app: name, bundleID: bundle, title: w.title, pid: pid))
                    }
                    continue
                }
                listed.append((w, id))
            }
            // Native tabs (Finder, Terminal, Ghostty...): every tab is its own window, all sharing one
            // frame, and only the selected one is on screen. The others aren't windows to tile.
            var localTabs: [WindowID: WindowID] = [:]
            var localOffscreen = Set<WindowID>()
            let offscreen = server.isEmpty ? [] : listed.filter { server[$0.id]?.onscreen == false }
            if !offscreen.isEmpty {
                let shown = listed.filter { server[$0.id]?.onscreen == true }.compactMap { s in s.el.frame.map { (s.id, $0, s.el) } }
                // Tab bars are read only when the frame alone is ambiguous: one Accessibility read per window.
                var tabBars: [WindowID: [String]?] = [:]
                for (w, id) in offscreen {
                    guard let f = w.frame else {
                        if known[id] == nil || offscreenMeansHidden { localOffscreen.insert(id) }
                        continue
                    }
                    var sibling = TabMatch.uniqueSibling(of: f, among: shown.map { ($0.0, $0.1) })
                    let same = shown.filter { TabMatch.uniqueSibling(of: f, among: [($0.0, $0.1)]) != nil }
                    if sibling == nil, same.count > 1 {
                        let candidates = same.map { s -> (id: WindowID, frame: CGRect, tabs: [String]?) in
                            if tabBars[s.0] == nil { tabBars[s.0] = .some(s.2.tabTitles) }
                            return (s.0, s.1, tabBars[s.0] ?? nil)
                        }
                        sibling = TabMatch.owner(of: f, title: w.title, among: candidates)
                    }
                    if let sibling {
                        localTabs[id] = sibling
                    } else if known[id] == nil {
                        localOffscreen.insert(id)  // not shown yet (still opening), or a stray hidden window
                    } else if offscreenMeansHidden {
                        // Its app took it off screen but keeps it listed (closed to the tray, say): it's
                        // counted as missing, and after a few looks gives its tile back.
                        localOffscreen.insert(id)
                    }
                }
            }
            for (w, id) in listed {
                if localTabs[id] != nil || localOffscreen.contains(id) { continue }
                if let floating = known[id] {
                    if let old = elements[id], !CFEqual(old, w) {
                        t.rewatch(w, id: id, refcon: refcon)
                        localRebound[id] = w.title
                    }
                    local[id] = Seen(el: w, pid: pid, info: nil, kind: floating ? .float : .tile)
                    continue
                }
                let attributes = traits(w, bundleID: bundle, layer: server[id]?.layer)
                let kind = attributes.kind
                guard kind != .ignore else { continue }
                t.watch(w, id: id, refcon: refcon)
                local[id] = Seen(el: w, pid: pid, info: WindowInfo(app: name, bundleID: bundle, title: attributes.title, pid: pid),
                                 kind: kind, frame: w.frame)
            }
            lock.withLock {
                result.seen.merge(local) { a, _ in a }
                result.minimized.formUnion(localMinimized)
                result.fullscreen.formUnion(localFullscreen)
                result.minimizedNew.merge(localMinimizedNew) { a, _ in a }
                result.tabs.merge(localTabs) { a, _ in a }
                for id in localOffscreen { result.offscreen[id] = pid }
                result.lifted.formUnion(localLifted)
                result.rebound.merge(localRebound) { a, _ in a }
                if existing[pid] == nil { result.newTrackers[pid] = t }
            }
        }
        return result
    }
}
