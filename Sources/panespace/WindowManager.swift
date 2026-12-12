import AppKit
import MacKit
import ApplicationServices
import Carbon
import PanespaceCore

private let logTime = ISO8601DateFormatter()

/// Thread-safe (stderr writes are atomic per line).
func log(_ s: String) {
    FileHandle.standardError.write(Data("\(logTime.string(from: Date())) panespace: \(s)\n".utf8))
}

enum Screens {
    /// NSScreen (bottom-left origin) → Accessibility coordinates (top-left origin of the primary screen).
    static func read() -> [Monitor] {
        let screens = NSScreen.screens
        guard let primary = screens.first else {
            let r = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            return [Monitor(id: 0, name: "fallback", frame: r, visibleFrame: r, isMain: true)]
        }
        let h = primary.frame.height
        func ax(_ r: NSRect) -> CGRect { CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height) }
        return screens.map { s in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return Monitor(id: id, name: s.localizedName, frame: ax(s.frame), visibleFrame: ax(s.visibleFrame),
                           isMain: s == primary)
        }
    }
}

/// Lock-protected integer, for focus generations read off the main thread.
final class Counter {
    private let lock = NSLock()
    private var v = 0
    var value: Int { lock.withLock { v } }
    func increment() -> Int { lock.withLock { v += 1; return v } }
}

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

    func unwatch(_ id: CGWindowID) { lock.withLock { _ = watched.remove(id) } }

    deinit { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
}

private func axCallback(_: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue().handleAX(element, notification as String)
}

/// Threading model:
/// - main thread: the model and all bookkeeping. Never waits on another app.
/// - `axQueue` (serial): every frame write and focus change, in command order.
/// - `syncQueue` (serial): window enumeration, one thread per app inside.
/// - `eventQueue` (serial): small reads triggered by notifications (focused window, frames, titles).
final class WindowManager {
    let model: Model
    let configURL: URL
    private(set) var configWarnings: [String] = []
    private let tap = EventTap()
    private let statusBar = StatusBar()
    private let border = FocusBorder()
    private let dropPreview = DropPreview()
    private let hintsOverlay = HintsOverlay()
    private let whichKey = WhichKeyPanel()
    let stats = Stats()
    /// When the command being applied was asked for (key press or CLI), to time it to the first frame.
    private var commandAt: Double?
    /// An app opened a window during the current drag: a tab being torn off its window. Its drop area shows while
    /// dragging; window discovery waits for the mouse-up, which `release` remembers to place it there.
    private var tearOff: pid_t?
    private var release: (point: CGPoint, at: Date, pid: pid_t?)?
    let chrome = MacChrome()
    private let switcher = SwitcherPanel()

    private let axQueue = DispatchQueue(label: "panespace.ax", qos: .userInteractive)
    private let syncQueue = DispatchQueue(label: "panespace.sync", qos: .userInitiated)
    private let eventQueue = DispatchQueue(label: "panespace.events", qos: .userInteractive)
    private let focusGeneration = Counter()

    private var trackers: [pid_t: AppTracker] = [:]
    private var elements: [WindowID: AXUIElement] = [:]
    private var pids: [WindowID: pid_t] = [:]
    private var hiddenByUs = Set<WindowID>()
    private var lastApplied: [WindowID: CGRect] = [:]
    /// Last size we wrote; when unchanged a move needs one AX call instead of three.
    private var appliedSize: [WindowID: CGSize] = [:]
    private var reappliedAt: [WindowID: Date] = [:]
    /// Times in a row an app moved its window back after we put it in its tile.
    private var fights: [WindowID: Int] = [:]
    /// The `for_window` rules (by index) already applied to each window.
    private var rulesRun: [WindowID: Set<Int>] = [:]
    /// Windows that left the layout for a while (minimized, app hidden, briefly unlisted): where they lived,
    /// so they come back to the same workspace instead of the focused one.
    private var parked: [WindowID: (workspace: String, floating: Bool, frame: CGRect?, spot: (neighbor: WindowID, before: Bool)?, until: Date)] = [:]
    /// Minimized windows and windows of hidden apps: out of the layout, but still listed in the switcher so they
    /// can be brought back. Picking one restores it (`focusWhenBack`) to where it was.
    private var away: [WindowID: (info: WindowInfo, el: AXUIElement, pid: pid_t, workspace: String, since: Date)] = [:]
    /// Apps whose focus-change notification is waiting out its burst.
    private var focusChangePending = Set<pid_t>()
    /// A window the switcher asked back from minimized/hidden: focused as soon as it's in the layout again.
    private var focusWhenBack: (id: WindowID, until: Date)?
    /// Windows in macOS full screen that Panespace had in the layout: listed in the switcher (picking one goes to
    /// its Space) and focused again when they come back to their tile.
    private var fullscreenAway: [WindowID: (info: WindowInfo, el: AXUIElement, pid: pid_t)] = [:]
    /// Until then, a window is on its way into macOS full screen: the Space hasn't switched yet, so
    /// `Spaces.summary()` still says desktop, but focusing anything now would yank the user back out of it.
    private var fullscreenGuardUntil = Date.distantPast
    /// New windows already seen listed-but-not-shown once (re-checked once, not on every sweep).
    private var offscreenSeen = Set<WindowID>()
    /// When a window last left the screen (closed, minimized, app hidden or quit). macOS then hands focus to
    /// some other window, often one on another workspace: that is not the user asking to go there.
    private var windowLostAt = Date.distantPast
    private var workspaceSwitchedAt = Date.distantPast
    /// Consecutive syncs a still-existing window was missing from its app's list.
    private var missing: [WindowID: Int] = [:]
    private var dragged: [WindowID: Bool] = [:]  // true = was resized
    /// Last frame each window reported, the baseline for diffing a mouse resize (apps snap sizes, so not `rect`).
    private var seenFrame: [WindowID: CGRect] = [:]
    /// The tiled window whose edge the user is dragging; its neighbours are re-tiled live around it.
    private var liveResize: WindowID?
    private var liveApplyBusy = false
    private var liveApplyAgain = false
    /// Mouse is up but `mouseUp` hasn't run yet; drag notifications still in flight count as the drag.
    private var mouseUpPending = false
    // Layout animation.
    private let animGeneration = Counter()
    private let liveFrames = FrameStore()
    /// Windows the running animation is moving; a newer layout picks them up mid-flight.
    private var animating = Set<WindowID>()
    /// After an animation, late move notifications for its windows are ours, not the app's.
    private var settling: [WindowID: Date] = [:]
    /// Windows whose real frame we don't know (new, or moved by their app or macOS): animate from a fresh read.
    private var unsure = Set<WindowID>()
    /// The workspace each monitor showed at the last layout, to tell which way a switch slides.
    private var shownOn: [MonitorID: String] = [:]
    /// The next layout jumps instead of gliding (the displays changed).
    private var instantNext = false
    /// Layouts wait until then (macOS is still running its own zoom animation).
    private var holdApplyUntil = Date.distantPast
    /// The title-bar double-click that already became a zoom.
    private var zoomedClick = 0
    // Trackpad gestures.
    private var trackpad: Trackpad?
    private let swipeTrack = SwipeTrack()
    /// A sideways swipe in progress: the workspaces either side, and (when windows follow the fingers live)
    /// where those neighbours' windows wait off-screen.
    private var swipe: (monitor: Monitor, prev: Workspace?, next: Workspace?, homes: [WindowID: CGRect])?
    /// After a swipe that didn't switch to them: where the neighbours' windows go back to before parking.
    private var swipeHomes: [WindowID: CGRect] = [:]
    /// The next apply follows a swipe's end.
    private var swipeJustEnded = false
    /// Windows their app made cover a whole display (a game's or player's borderless full screen), and that
    /// frame. Panespace leaves them be until the app shrinks them again.
    private var appFullscreen: [WindowID: CGRect] = [:]
    /// The last click on a window's green (full-screen) button: that one full screen becomes Panespace's zoom.
    private var greenButton: (id: WindowID, at: Date)?
    /// Windows in macOS full screen right now (on their own Space): kept out of the layout until they leave.
    private var nativeFullscreen = Set<WindowID>()
    /// New windows left alone because they were born full screen (logged once each).
    private var fullscreenSkipped = Set<WindowID>()
    /// Until then, macOS is sliding between Spaces: window moves are its animation, not the app's.
    private var spaceSettleUntil = Date.distantPast

    /// The user is in (or sliding into) a macOS full-screen Space: a video, a game, a player. Focusing a desktop
    /// window, or Panespace itself, from there would pull them out of it or take the keyboard away from it.
    /// Cheap: the Spaces summary as of the last space change. `inFullscreenSpaceNow` asks the window server.
    private var inFullscreenSpace: Bool { Date() < fullscreenGuardUntil || spaces.activeIsFullscreen }
    private var inFullscreenSpaceNow: Bool { inFullscreenSpace || Spaces.summary().activeIsFullscreen }

    private func guardFullscreenTransition() {
        fullscreenGuardUntil = max(fullscreenGuardUntil, Date().addingTimeInterval(1.5))
        border.hide()
        // The guard hides the border; bring it back once it's over, wherever focus ended up.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.55) { [weak self] in self?.updateBorder() }
    }
    /// The layout being applied comes from the user's own command (not an app or macOS event).
    private var userAsked = false
    /// The keyboard is on a window Panespace doesn't manage (picture-in-picture, an overlay, the desktop), so
    /// `lastFocused` no longer says where it is. The next command focuses the model's window again.
    private var focusOutside = false
    /// The pointer came onto this display while a window Panespace doesn't manage (an app's popup, a prompt, a
    /// panel) was over its tiles: nothing is focused or raised there until the user picks a window, so the popup
    /// stays in front and keeps the keyboard.
    private var yielded: MonitorID?
    private var modDrag: ModDrag?
    /// Bumped on every mod-drag begin and end, so a hit test that lands after its drag ended is dropped.
    private var modDragGeneration = 0
    private var lastFocused: WindowID?
    /// The display `lastFocused` was on when it got focus. Moved to another display, it's focused again there, so
    /// the menu bar (and Spotlight, and new windows) follow it.
    private var lastFocusedOn: MonitorID?
    private var pendingFocus: (id: WindowID, until: Date)?
    private var lastFocusedMonitor: MonitorID?
    private let focusHolder = FocusHolder()
    private var applyQueued = false
    private var syncScope: SyncScope?
    private var syncInFlight = false
    private var startup = true
    /// The user gave a command before the first scan finished: the saved session's focus must not override it.
    private var commandedDuringStartup = false
    private var capsActive = false
    private var lastMouseMove = Date.distantPast
    private var secureInput = false
    private var timers: [Timer] = []
    private let debug = ProcessInfo.processInfo.environment["PANESPACE_DEBUG"] != nil
    /// AX and event-tap callbacks hold this pointer, so the manager is retained for the life of the process.
    private lazy var refcon: UnsafeMutableRawPointer = Unmanaged.passRetained(self).toOpaque()

    /// Session saved across restarts (window → workspace). /tmp is wiped on reboot, when window IDs change.
    private struct Session: Codable {
        struct Entry: Codable {
            var id: UInt32
            var workspace: String?
            var floating: Bool
            var bundle: String
        }
        var focused: String
        var windows: [Entry]
    }
    private static let sessionPath = "/tmp/panespace-\(getuid())-session.json"
    private var restoring: Session?
    private var lastSavedSession: Data?

    init(configURL: URL) {
        self.configURL = configURL
        let (cfg, warnings) = WindowManager.loadConfig(configURL)
        configWarnings = warnings
        model = Model(config: cfg, monitors: Screens.read())
        if let d = FileManager.default.contents(atPath: Self.sessionPath) {
            restoring = try? JSONDecoder().decode(Session.self, from: d)
        }
    }

    // MARK: Stall watchdog

    /// What the main thread last started (a command, a layout, an Accessibility notification), for the watchdog.
    private let doingLock = NSLock()
    private var _doing = "idle"
    private func doing(_ s: @autoclosure () -> String) { let v = s(); doingLock.withLock { _doing = v } }
    private var watchdog: DispatchSourceTimer?

    /// Keys, focus and layout all wait on the main thread: when it doesn't answer for 250 ms, record how long and
    /// what it was doing (`panespace stats`, and the log past a second), so a freeze is found rather than guessed at.
    private func startWatchdog() {
        let q = DispatchQueue(label: "panespace.watchdog", qos: .utility)
        let lock = NSLock()
        var sent: Double?
        var doingThen: String?
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1, repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            let pending: Double? = lock.withLock { sent }
            if let since = pending {
                if now - since > 0.25, lock.withLock({ doingThen == nil }) {
                    let d = self.doingLock.withLock { self._doing }
                    lock.withLock { doingThen = d }
                }
                return
            }
            lock.withLock { sent = now }
            DispatchQueue.main.async {
                let (since, d) = lock.withLock { () -> (Double?, String?) in
                    defer { sent = nil; doingThen = nil }
                    return (sent, doingThen)
                }
                guard let since else { return }
                let ms = (CACurrentMediaTime() - since) * 1000
                guard ms > 250 else { return }
                let what = d ?? "?"
                self.stats.stall(ms, doing: what)
                if ms > 1000 { log(String(format: "main thread stalled %.0f ms during %@", ms, what)) }
            }
        }
        t.resume()
        watchdog = t
    }

    private func timed<T>(_ label: @autoclosure () -> String, _ body: () -> T) -> T {
        guard debug else { return body() }
        let t = DispatchTime.now().uptimeNanoseconds
        let r = body()
        log(String(format: "%@ %.2f ms", label(), Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6))
        return r
    }

    // MARK: Lifecycle

    func start() {
        _ = refcon
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        tap.onCommand = { [unowned self] cmd, at in runCommand(cmd, keyAt: at) }
        tap.onMouseUp = { [unowned self] in mouseUp() }
        tap.onMouseDown = { [unowned self] in clicked(at: $0) }
        tap.onMouseMoved = { [unowned self] in mouseMoved($0) }
        tap.onDrag = { [unowned self] in windowDragged(to: $0) }
        tap.onModDrag = { [unowned self] phase, p in
            switch phase {
            case .begin(let resize): modDragBegan(at: p, resize: resize)
            case .move: modDragMoved(to: p)
            case .end: modDragEnded(at: p)
            }
        }
        if !tap.start() { log("could not create the event tap; hotkeys are disabled") }
        startWatchdog()
        applyBindings()
        if !IPC.serve({ [unowned self] in handleIPC($0, $1) }, offMain: { type, _ in type == "get_windows" ? allWindowsJSON() : nil }) {
            log("could not open \(IPC.socketPath)")
        }

        let nc = NSWorkspace.shared.notificationCenter
        func pid(_ n: Notification) -> pid_t? {
            (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
        }
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [unowned self] n in
            guard let p = pid(n) else { return }
            requestSync(.apps([p]))
            // Apps often answer AX only a moment after launch: look again soon, then a few more times.
            for d in [0.15, 0.4, 0.8, 1.5, 3] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.requestSync(.apps([p])) } }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [unowned self] n in
            guard let p = pid(n) else { return }
            windowLostAt = Date()
            trackers[p] = nil
            requestSync(.apps([p]))
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [unowned self] n in
            refreshOSFocus()
            // A prompt that just came up: look right away rather than at the next 2-second tick.
            if let name = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.localizedName,
               Self.systemPrompts.contains(name) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.watchWindowServer() }
            }
            if let p = pid(n) { requestSync(.apps([p])) }  // also catches windows that never announced themselves
        }
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [unowned self] n in
                if let p = pid(n) { requestSync(.apps([p])) }
            }
        }
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [unowned self] _ in
            spaceSettleUntil = Date().addingTimeInterval(1.5)
            requestSync(.all)
            checkSpaces()
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [unowned self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.screensChanged()
                self.updateTrackpad(restart: true)  // trackpads can stop reporting after sleep
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [unowned self] _ in screensChanged() }

        // Idle cost: no app is asked anything unless something changed. Once in a while, a full sweep as a
        // safety net for ghosts; in between, a cheap look at the window server's list (no app involved) spots
        // windows that appeared or vanished without telling us, and only their apps get scanned.
        let sweep = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [unowned self] _ in
            requestSync(.all)
            pruneStale()
            stats.sampleCPU()
        }
        sweep.tolerance = 5
        let tick = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [unowned self] _ in
            watchWindowServer()
            let s = IsSecureEventInputEnabled()
            if s != secureInput { secureInput = s; updateStatus() }
            saveSession()  // only writes when something moved; survives crashes and kills
            checkSpaces()
        }
        tick.tolerance = 0.5  // lets macOS batch our wake-ups with others
        timers += [sweep, tick]

        statusBar.install(manager: self)
        watchConfig()
        inputSourceObserver = KeyboardLayout.observe { [weak self] in self?.inputSourceChanged() }
        checkSpaces()
        if let want = model.config.immersive { chrome.set(want) }
        requestSync(.all)
        for c in model.config.execs + model.config.execAlways { exec(c) }
        if !configWarnings.isEmpty { log("config warnings:\n  " + configWarnings.joined(separator: "\n  ")) }
        log("started with \(model.monitors.count) monitor(s); config \(configURL.path)")
    }

    func shutdown() {
        cleanup()
        exit(0)
    }

    /// Everything quitting must undo, however it quits (menu, signal, logout, an update relaunching it).
    /// Windows first: if launchd runs out of patience, the parked windows matter most.
    func cleanup() {
        guard !cleanedUp else { return }
        cleanedUp = true
        saveSession()
        restoreAllWindows()
        CapsLock.disable()
        chrome.restore()
        unlink(IPC.socketPath)
    }
    private var cleanedUp = false
    /// Focus jobs that run beside an animation: serial, so an older one can never land after a newer one.
    private static let focusQueue = DispatchQueue(label: "panespace.focus", qos: .userInteractive)

    /// Puts every window we parked off-screen back where the user can reach it.
    func restoreAllWindows() {
        swipeTrack.finish()  // a swipe in progress only ends when main says so: end it, or the wait below never returns
        _ = animGeneration.increment()
        axQueue.sync {}  // let queued moves finish first
        for id in hiddenByUs {
            guard let el = elements[id], let w = model.windows[id] else { continue }
            let m = w.workspace.flatMap { model.monitor($0.monitorID) } ?? model.mainMonitor
            let v = m.visibleFrame
            if w.isFloating, let f = w.floatingFrame, v.intersects(f) {
                el.setFrame(f)
            } else {
                let s = el.size ?? CGSize(width: v.width * 0.6, height: v.height * 0.6)
                let size = CGSize(width: min(s.width, v.width), height: min(s.height, v.height))
                el.setFrame(CGRect(x: v.midX - size.width / 2, y: v.midY - size.height / 2,
                                   width: size.width, height: size.height))
            }
        }
        hiddenByUs.removeAll()
    }

    /// Drops bookkeeping for windows that are no longer managed. `forget` clears all of it when a window goes;
    /// this catches anything a path missed, so a long-running daemon can't slowly collect stale entries
    /// (or act on a stale one if macOS reuses the window ID).
    private func pruneStale() {
        let live = Set(model.windows.keys)
        let before = elements.count + lastApplied.count + seenFrame.count + settling.count + rulesRun.count
        func keep<V>(_ d: inout [WindowID: V]) { d = d.filter { live.contains($0.key) } }
        keep(&elements); keep(&pids); keep(&lastApplied); keep(&appliedSize); keep(&reappliedAt); keep(&fights)
        keep(&rulesRun); keep(&missing); keep(&dragged); keep(&seenFrame); keep(&appFullscreen); keep(&settling)
        settling = settling.filter { $0.value > Date() }
        hiddenByUs.formIntersection(live)
        unsure.formIntersection(live)
        animating.formIntersection(live)
        liveFrames.keep(live)
        let server = Set(windowServerSnapshot().keys)
        if !server.isEmpty {
            fullscreenSkipped.formIntersection(server)
            nativeFullscreen.formIntersection(server)
            fullscreenOnReturn.formIntersection(server)
            // Back in the layout some other way, or closed: no longer one to offer in the switcher.
            fullscreenAway = fullscreenAway.filter { server.contains($0.key) && !live.contains($0.key) }
            parked = parked.filter { server.contains($0.key) && $0.value.until > Date() }
        }
        if debug {
            let after = elements.count + lastApplied.count + seenFrame.count + settling.count + rulesRun.count
            if after != before { log("pruned \(before - after) stale per-window entries") }
        }
    }

    /// On-screen normal windows → their app, as of the last look.
    private var serverWindows: [CGWindowID: pid_t] = [:]

    /// Diffs the window server's on-screen list (one local call, no app is asked) and scans just the apps
    /// whose windows came or went. Catches windows that never announce themselves, and tab switches.
    private func watchWindowServer() {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return }
        let me = getpid()
        var now: [CGWindowID: pid_t] = [:]
        now.reserveCapacity(serverWindows.count)
        var above: [CGRect] = []  // normal windows in front of the one being looked at
        var buried = Set<pid_t>()
        promptRaises = promptRaises.filter { now0 in list.contains { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == now0.key } }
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
        for p in buried { bringPromptForward(p) }
        guard now != serverWindows else { return }
        var changed = Set<pid_t>()
        for (id, p) in now where serverWindows[id] == nil { changed.insert(p) }
        for (id, p) in serverWindows where now[id] == nil { changed.insert(p) }
        serverWindows = now
        if !changed.isEmpty { requestSync(.apps(changed)) }
    }

    /// Background processes whose windows are system prompts the user must answer.
    static let systemPrompts: Set<String> = [
        "universalAccessAuthWarn", "UserNotificationCenter", "SecurityAgent", "CoreServicesUIAgent", "coreautha",
        "CoreLocationAgent", "AuthenticationServicesAgent", "tccd",
    ]

    private var promptRaises: [CGWindowID: Int] = [:]
    private static let promptQueue = DispatchQueue(label: "panespace.prompts", qos: .userInitiated)

    private func bringPromptForward(_ pid: pid_t) {
        if debug { log("prompt: \(pid) is under other windows; bringing it forward") }
        NSRunningApplication(processIdentifier: pid)?.activate(options: [])
        // Not on axQueue: these processes often don't answer Accessibility at all, and every layout write would
        // wait behind them.
        Self.promptQueue.async {
            let app = AXUIElement.app(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            for w in app.windows {
                AXUIElementSetMessagingTimeout(w, 0.2)
                w.perform(kAXRaiseAction)
            }
        }
    }

    private func saveSession() {
        let entries = model.sessionSnapshot().map {
            Session.Entry(id: $0.id, workspace: $0.workspace, floating: $0.floating,
                          bundle: model.windows[$0.id]?.info.bundleID ?? "")
        }
        guard let data = try? JSONEncoder().encode(Session(focused: model.focusedWorkspace.name, windows: entries)),
              data != lastSavedSession else { return }
        lastSavedSession = data
        FileManager.default.createFile(atPath: Self.sessionPath, contents: data, attributes: [.posixPermissions: 0o600])
    }

    // MARK: Config

    static func loadConfig(_ url: URL) -> (Config, [String]) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? DefaultConfig.text.write(to: url, atomically: true, encoding: .utf8)
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? DefaultConfig.text
        // Key names mean US positions unless the config lets them follow the keyboard layout, which is only known
        // once it's parsed: parse again with the layout if it's on (parsing takes well under a millisecond).
        Keys.layout = nil
        var c = Config.parse(text)
        if c.keyLayoutFollowsInput, let layout = KeyboardLayout.current() {
            Keys.layout = layout
            c = Config.parse(text)
        }
        return (c, c.warnings)
    }

    private var configWatcher: DispatchSourceFileSystemObject?
    private var configReloadWork: DispatchWorkItem?
    private var lastConfigText: String?

    /// Hot reload: the config is read again whenever it's saved. Editors often save by replacing the file,
    /// so the watch is re-armed after a rename or delete (and retried until the new file exists).
    private func watchConfig() {
        configWatcher?.cancel()
        configWatcher = nil
        if lastConfigText == nil { lastConfigText = try? String(contentsOf: configURL, encoding: .utf8) }
        let fd = open(configURL.path, O_EVTONLY)
        guard fd >= 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.watchConfig() }
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename, .delete],
                                                            queue: .main)
        src.setEventHandler { [weak self, unowned src] in
            guard let self else { return }
            let replaced = !src.data.isDisjoint(with: [.rename, .delete])
            configReloadWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if replaced { watchConfig() }
                // Only when the text really changed (saving twice, or a touch, does nothing).
                let text = try? String(contentsOf: configURL, encoding: .utf8)
                guard let text, text != lastConfigText else { return }
                lastConfigText = text
                log("config changed on disk; reloading")
                reload()
            }
            configReloadWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)  // editors write in bursts
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        configWatcher = src
    }

    private var inputSourceObserver: NSObjectProtocol?

    /// Another keyboard layout was picked: bindings follow it (when `key_layout auto`).
    private func inputSourceChanged() {
        guard model.config.keyLayoutFollowsInput, KeyboardLayout.current() != Keys.layout else { return }
        let (c, w) = WindowManager.loadConfig(configURL)
        configWarnings = w
        model.setConfig(c)
        applyBindings()
        log("keyboard layout changed; bindings follow it")
    }

    func reload() {
        lastConfigText = try? String(contentsOf: configURL, encoding: .utf8)
        let before = model.config.immersive
        let (c, w) = WindowManager.loadConfig(configURL)
        configWarnings = w
        model.setConfig(c)
        lastApplied.removeAll()
        applyBindings()
        if let want = c.immersive, want != before { chrome.set(want) }
        for cmd in c.execAlways { exec(cmd) }
        log(w.isEmpty ? "config reloaded" : "config reloaded with warnings:\n  " + w.joined(separator: "\n  "))
        apply()
    }

    private func applyBindings() {
        let caps = model.config.usesCapsLock
        if caps != capsActive {  // hidutil only when the setting changes, not on every mode switch
            if caps { CapsLock.enable() } else { CapsLock.disable() }
            capsActive = caps
        }
        tap.setBindings(model.config.modes[model.mode] ?? [:], trackMouseMoves: model.config.focusFollowsMouse || model.config.perOutputWorkspaces,
                        floatingModifier: model.config.floatingModifier, capsLock: caps,
                        interceptFullscreen: model.config.interceptNativeFullscreen,
                        oneShot: model.config.oneShotModes.contains(model.mode),
                        scrollWorkspaces: model.config.workspaceScroll,
                        defaults: model.config.modes["default"] ?? [:])
        updateTrackpad()
        updateStatus()
        let m = model.focusedMonitor.id
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == m
        } ?? NSScreen.main
        let on = model.mode != "default" && model.config.whichKey
        whichKey.update(mode: on ? model.mode : nil,
                        groups: on ? WhichKey.groups(model.config.modes[model.mode] ?? [:]) : [], on: screen)
    }

    // MARK: Commands

    /// Never touches another app synchronously: model update, then the AX work is queued.
    @discardableResult
    func runCommand(_ text: String, keyAt: Double? = nil) -> CommandResult {
        doing("command '\(text)'")
        stats.command()
        if startup { commandedDuringStartup = true }
        commandAt = keyAt ?? CACurrentMediaTime()
        defer { commandAt = nil }
        // A key, the menu or the CLI: allowed to take the user out of a full-screen Space, but only by changing
        // where focus goes (a workspace, another window). The leader key, a mode, a toggle: stay in the video.
        let fullscreenBefore = inFullscreenSpaceNow
        let targetBefore = (model.focusedWindow?.id, model.focusedWorkspace.name)
        userAsked = true
        defer { userAsked = false }
        yielded = nil
        if focusOutside, !fullscreenBefore {
            // e.g. a click on a PiP window, then alt+N for the workspace already shown: bring the keyboard back.
            focusOutside = false
            lastFocused = nil
            pendingFocus = nil
            focusHolder.release()
        }
        // `[criteria] focus` on a window that's minimized (or its app hidden): bring it back.
        if let parsed = try? CommandParser.parse(text), parsed.count == 1, parsed[0].command == .focusTarget,
           let c = parsed[0].criteria, let crit = try? Criteria.parse(c),
           !model.windows.values.contains(where: crit.matches),
           let (id, a) = away.first(where: { crit.matches(WindowNode(id: $0.key, info: $0.value.info)) }) {
            bringBack(id, a.el, pid: a.pid)
            return CommandResult()
        }
        let modeBefore = model.mode
        let r = timed("model.run '\(text)'") { model.run(text) }
        if fullscreenBefore {
            if targetBefore != (model.focusedWindow?.id, model.focusedWorkspace.name) {
                focusOutside = false
                lastFocused = nil
                pendingFocus = nil
                focusHolder.release()
            } else {
                userAsked = false
            }
        }
        if model.focusedWorkspace.name != targetBefore.1 { workspaceSwitchedAt = Date() }
        perform(r.effects)
        if model.mode != modeBefore { applyBindings() }
        if !r.ok { log("command '\(text)': \(r.errors.joined(separator: "; "))") }
        timed("apply") { apply() }
        return r
    }

    private func perform(_ effects: [Effect]) {
        for e in effects {
            switch e {
            case .exec(let c): exec(c)
            case .close(let id):
                if let el = elements[id] { axQueue.async { el.element(kAXCloseButtonAttribute)?.perform(kAXPressAction) } }
            case .reload: DispatchQueue.main.async { self.reload() }
            case .exit: DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.shutdown() }
            case .immersive(let t):
                chrome.set(t == .toggle ? !chrome.isImmersive : t == .enable)
                updateStatus()
            case .switcher: DispatchQueue.main.async { self.openSwitcher() }
            case .hints(let swap): DispatchQueue.main.async { self.openHints(swap: swap) }
            case .nativeFullscreen(let id, let t): nativeFullscreen(id, t)
            }
        }
    }

    /// Real macOS full screen. The window leaves the layout while it's there (checkSpaces parks it) and goes back
    /// to its tile when it leaves. Whatever window is in front and already full screen is the one to take out:
    /// the layout doesn't hold it, so the model's focused window is some other one.
    private func nativeFullscreen(_ id: WindowID?, _ t: Toggle) {
        let target = id.flatMap { elements[$0] }
        // Only on the way in: leaving must let focus and the border come back right away.
        if (t == .enable && target != nil) || (t == .toggle && !inFullscreenSpaceNow && target != nil) {
            guardFullscreenTransition()
        }
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        axQueue.async {
            if t != .enable, let pid = frontPid, let front = AXUIElement.app(pid).focusedWindow, front.isFullScreen {
                front.set("AXFullScreen", false)
                return
            }
            guard t != .disable, let el = target, !el.isFullScreen else { return }
            el.set("AXFullScreen", true)
        }
    }

    /// The window switcher, on the focused monitor. Picking a window goes to its workspace and focuses it;
    /// dismissing it gives the keyboard back to the window that had it.
    private func openSwitcher() {
        let m = model.focusedMonitor
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == m.id
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }  // no display at all (mid-wake)
        let aside = away.sorted { $0.key < $1.key }.map { id, a in
            SwitcherEntry(id: id, app: a.info.app, bundleID: a.info.bundleID, pid: a.pid, title: a.info.title,
                          workspace: a.workspace, isFloating: false, isAway: true)
        }
        let fullscreen = fullscreenAway.sorted { $0.key < $1.key }.map { id, f in
            SwitcherEntry(id: id, app: f.info.app, bundleID: f.info.bundleID, pid: f.pid, title: f.info.title,
                          workspace: nil, isFloating: false, isAway: true, isFullScreen: true)
        }
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let fromFullscreen = inFullscreenSpaceNow
        switcher.show(fullscreen + model.switcherEntries() + aside, on: screen.visibleFrame) { [weak self] id in
            guard let self else { return }
            if id == nil, fromFullscreen, let pid = frontPid, pid != getpid() {
                // Opened over a full-screen video and dismissed: give the keyboard back to it, don't leave its Space.
                NSRunningApplication(processIdentifier: pid)?.activate()
                return
            }
            userAsked = true
            defer { userAsked = false }
            if let id, let f = fullscreenAway[id] {
                // On its own Space: focusing it makes macOS slide there. Nothing else may take focus meanwhile.
                guardFullscreenTransition()
                lastFocused = nil
                pendingFocus = nil
                _ = focusGeneration.increment()
                return axQueue.async { Focus.focus(pid: f.pid, windowID: id, element: f.el) }
            }
            if let id, let a = away[id] { return bringBack(id, a.el, pid: a.pid) }
            if let id, model.windows[id] != nil { model.osFocused(id) }
            lastFocused = nil  // the switcher had the keyboard: always focus again
            pendingFocus = nil
            apply()
        }
    }

    /// Un-minimizes (or unhides the app of) a window picked in the switcher. The next scan puts it back where it
    /// was and focuses it.
    private func bringBack(_ id: WindowID, _ el: AXUIElement, pid: pid_t) {
        focusWhenBack = (id, Date().addingTimeInterval(3))
        axQueue.async {
            if let app = NSRunningApplication(processIdentifier: pid), app.isHidden { app.unhide() }
            el.set(kAXMinimizedAttribute, false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.requestSync(.apps([pid])) }
    }

    /// Window hints over every visible window. Picking one focuses it (or swaps it with the focused one); either
    /// way the keyboard goes back to a real window afterwards.
    private func openHints(swap: Bool) {
        hintsOverlay.show(model.hints()) { [weak self] id in
            guard let self else { return }
            userAsked = true
            defer { userAsked = false }
            if let id, model.windows[id] != nil { model.pickHint(id, swap: swap) }
            lastFocused = nil
            pendingFocus = nil
            apply()
        }
    }

    private func exec(_ cmd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = (env["PATH"].map { $0 + ":" } ?? "") + "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { log("exec '\(cmd)' failed: \(error)") }
    }

    func handleIPC(_ type: String, _ payload: String) -> String {
        switch type {
        case "run_command", "command":
            let r = runCommand(payload)
            var d: [String: Any] = ["success": r.ok]
            if !r.ok { d["error"] = r.errors.joined(separator: "; ") }
            return IPC.json([d])
        case "get_tree": return IPC.json(model.treeJSON())
        case "get_workspaces": return IPC.json(model.workspacesJSON())
        case "get_binding_modes": return IPC.json(model.config.modes.keys.sorted())
        case "get_bindings":
            return IPC.json((model.config.modes[model.mode] ?? [:]).map { ["key": $0.key.description, "command": $0.value] })
        case "get_config": return IPC.json(["path": configURL.path, "warnings": configWarnings])
        case "get_version": return IPC.json(["version": panespaceVersion])
        case "get_stats":
            return IPC.json(stats.json(windows: model.windows.count, workspaces: model.workspaces.count,
                                       displays: model.monitors.count))
        default: return IPC.json(["success": false, "error": "unknown message type '\(type)'"])
        }
    }

    // MARK: Events

    func handleAX(_ el: AXUIElement, _ n: String) {
        doing("Accessibility notification \(n)")
        var pid: pid_t = 0
        AXUIElementGetPid(el, &pid)  // local, no round trip to the app
        switch n {
        case kAXWindowMovedNotification, kAXWindowResizedNotification:
            // Our own animation frames echo back here, per window per frame. Drop them before the 3 AX reads below
            // compete with the apps (and our own writes) for nothing.
            if !animating.isEmpty || !settling.isEmpty, let id = elements.first(where: { CFEqual($0.value, el) })?.key,
               animating.contains(id) || (settling[id].map { Date() < $0 } ?? false) { return }
            let resized = n == kAXWindowResizedNotification
            eventQueue.async { [weak self] in
                guard let id = el.windowID else { return }
                let frame = el.frame
                let fullScreen = el.isFullScreen
                DispatchQueue.main.async { self?.windowMoved(id, pid: pid, frame: frame, resized: resized, fullScreen: fullScreen) }
            }
        case kAXTitleChangedNotification:
            eventQueue.async { [weak self] in
                guard let id = el.windowID else { return }
                let title = el.title
                DispatchQueue.main.async {
                    guard let self, var info = self.model.windows[id]?.info, info.title != title else { return }
                    info.title = title
                    self.model.updateInfo(id, info)
                    self.runRules(id)
                }
            }
        case kAXFocusedWindowChangedNotification:
            // Some apps send these in bursts (a web app retitling its tab, a chat app's notifications): one look
            // and one scan per burst, not one per notification.
            guard focusChangePending.insert(pid).inserted else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                focusChangePending.remove(pid)
                refreshOSFocus()
                requestSync(.apps([pid]))
            }
        case kAXUIElementDestroyedNotification:
            // Closed: give its space back right away instead of waiting for a rescan.
            if let id = elements.first(where: { CFEqual($0.value, el) })?.key {
                windowLostAt = Date()
                forget(id)
                scheduleApply()
            }
            requestSync(.apps([pid]))
        default:  // window created/minimized, app hidden/shown
            if n == kAXWindowCreatedNotification, tap.isMouseDown, tap.click.dragged, dragStartedInTabStrip(of: pid) {
                // A tab torn off is a standard window; a drag image (text, links, files) is not.
                eventQueue.async { [weak self] in
                    guard el.subrole == (kAXStandardWindowSubrole as String) else { return }
                    DispatchQueue.main.async {
                        guard let self, self.tap.isMouseDown else { return }
                        self.tearOff = pid
                    }
                }
            }
            if n == kAXWindowMiniaturizedNotification || n == kAXApplicationHiddenNotification { windowLostAt = Date() }
            requestSync(.apps([pid]))
            // The notification can come before the window reports itself minimized (or shown again): look once
            // more after the Dock animation, or it would stay in (or out of) the layout until the next sweep.
            if n == kAXWindowMiniaturizedNotification || n == kAXWindowDeminiaturizedNotification {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.requestSync(.apps([pid])) }
            }
        }
    }

    private func windowMoved(_ id: WindowID, pid: pid_t, frame: CGRect?, resized: Bool, fullScreen: Bool) {
        guard let w = model.windows[id], modDrag == nil else { return }
        // Going into macOS full screen (a video, a music player, a game): never fight the transition. A scan of
        // its app sets the window aside like a minimized one; it comes back to its tile when it leaves.
        if fullScreen {
            guardFullscreenTransition()
            return requestSync(.apps([pid]))
        }
        // Our own animation frames, and their stragglers.
        if animating.contains(id) || (settling[id].map { Date() < $0 } ?? false) { return }
        let click = tap.click
        let clicking = tap.isMouseDown || mouseUpPending
        // A title-bar double-click: macOS zoomed (or unzoomed) the window. Make it Panespace's zoom instead.
        if resized, !w.isFloating, click.count >= 2, !click.dragged, click.seq != zoomedClick,
           clicking || Date().timeIntervalSince(click.upAt) < 0.6,
           let r = lastApplied[id], r.contains(click.down), click.down.y - r.minY < 52 {
            return titleBarZoom(id, click: click.seq)
        }
        // Only a real drag is the user moving or resizing; a still click that moved the window was the app.
        // Only the window the drag started on (its frame, give or take its resize margin): another window that
        // happens to move during a text selection or a file drag isn't being dragged.
        let pressed = (w.isFloating ? w.floatingFrame : lastApplied[id] ?? w.rect)?.insetBy(dx: -10, dy: -10).contains(click.down) ?? false
        if clicking && click.dragged {
            if let live = liveResize, live != id { return }  // our own re-tiling of its neighbours
            guard pressed, let f = frame else { return }
            // Decided once per drag, from the geometry rather than the notification: macOS also sends "resized"
            // when a window moves onto a display of another scale, and our own writes echo back mid-drag.
            if dragged[id] == nil {
                let base = (w.isFloating ? w.floatingFrame : nil) ?? seenFrame[id] ?? lastApplied[id] ?? w.rect
                guard let isResize = dragKind(f, from: base, down: click.down) else { return }
                dragged[id] = isResize
            }
            if dragged[id] == true, !w.isFloating {
                liveResize = id
                model.userResized(id, from: seenFrame[id] ?? lastApplied[id], to: f)
                seenFrame[id] = f
                liveApply()
                clampLiveResize(id, f)
            }
            border.hide()
            return
        }
        if let frame { seenFrame[id] = frame; model.noteSeenSize(id, frame.size) }
        // Floating: wherever it goes (its app, Rectangle, a keyboard shortcut) is its new home.
        if w.isFloating {
            if let f = frame, !hiddenByUs.contains(id), onScreen(f) { model.syncFloatingFrame(id, f) }
            return
        }
        // The app made its window cover a whole display (a game's or video player's borderless full screen):
        // its call. Leave it until the app shrinks it again, then put it back in its tile.
        if let f = frame, !w.isFloating, coversDisplay(f), !(lastApplied[id].map { $0.insetBy(dx: -2, dy: -2).contains(f) } ?? false) {
            appFullscreen[id] = f
            return
        }
        if appFullscreen.removeValue(forKey: id) != nil {
            lastApplied[id] = nil
            appliedSize[id] = nil
            unsure.insert(id)
            return scheduleApply()
        }
        // macOS sliding between Spaces, or the user away in a full-screen Space: not the app moving its window.
        if Date() < spaceSettleUntil || spaces.activeIsFullscreen { return }
        // The app moved its own window (e.g. restored a saved frame). Put it back, at most once a second
        // so apps that snap sizes (terminals) can't make us loop.
        guard let target = lastApplied[id], let f = frame,
              Date().timeIntervalSince(reappliedAt[id] ?? .distantPast) > 1 else { return }
        if abs(f.minX - target.minX) > 2 || abs(f.minY - target.minY) > 2
            || abs(f.width - target.width) > 30 || abs(f.height - target.height) > 30 {
            // Third time in a row within a few seconds: the app insists (an emulator keeping its aspect ratio).
            // Let it have its frame until the layout itself changes, instead of flickering forever.
            let last = reappliedAt[id] ?? .distantPast
            fights[id] = Date().timeIntervalSince(last) < 4 ? (fights[id] ?? 0) + 1 : 1
            if fights[id]! >= 3 {
                if debug { log("window \(id) keeps resizing itself; leaving it at \(f)") }
                lastApplied[id] = f
                appliedSize[id] = f.size
                return
            }
            reappliedAt[id] = Date()
            lastApplied[id] = nil
            appliedSize[id] = nil
            unsure.insert(id)
            scheduleApply()
        }
    }

    /// Mostly on a display: a frame worth remembering for a floating window (not one parked in a corner).
    private func onScreen(_ f: CGRect) -> Bool {
        let area = f.width * f.height
        guard area > 0 else { return false }
        return model.monitors.contains { m in
            let i = m.visibleFrame.intersection(f)
            return !i.isNull && i.width * i.height >= area * 0.3
        }
    }

    private func coversDisplay(_ f: CGRect) -> Bool {
        model.monitors.contains { f.insetBy(dx: -2, dy: -2).contains($0.frame) }
    }

    /// A click in a window's top-left corner might be on its green button: check, off the main thread (the hit
    /// test asks the app). That window's next macOS full screen becomes Panespace's zoom instead.
    private func clicked(at p: CGPoint) {
        // The user picks the window now: a focus Panespace asked for a moment ago (still queued, or awaiting its
        // report) must neither land after this click nor make its report look stale.
        pendingFocus = nil
        _ = focusGeneration.increment()
        guard model.config.interceptNativeFullscreen, let w = model.window(at: p),
              let r = w.isFloating ? w.floatingFrame : lastApplied[w.id], p.x - r.minX < 100, p.y - r.minY < 60 else { return }
        let id = w.id
        eventQueue.async { [weak self] in
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
                  hit?.subrole == kAXFullScreenButtonSubrole as String else { return }
            DispatchQueue.main.async { self?.greenButton = (id, Date()) }
        }
    }

    /// macOS zoomed the window after a title-bar double-click: toggle Panespace's zoom (fullscreen) instead.
    /// The layout waits out macOS's own zoom animation so the two don't fight, then glides from where it ended.
    private func titleBarZoom(_ id: WindowID, click: Int) {
        zoomedClick = click
        settling[id] = Date().addingTimeInterval(0.3)
        holdApplyUntil = Date().addingTimeInterval(0.25)
        model.run("zoom toggle", on: id)
        unsure.insert(id)
        lastApplied[id] = nil
        appliedSize[id] = nil
        scheduleApply()
    }

    /// Reads which window the OS has focused, off the main thread, and follows it.
    private func refreshOSFocus(recheck: Bool = false, retry: Bool = true) {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let pid = front.processIdentifier
        guard pid != getpid() else { return }
        eventQueue.async { [weak self] in
            let id = AXUIElement.app(pid).focusedWindow?.windowID
            DispatchQueue.main.async {
                guard let self else { return }
                if let id { return self.osFocusReported(id, recheck: recheck) }
                // Cmd-Tab can land before the app has a focused window to report: ask once more shortly.
                if retry {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.refreshOSFocus(recheck: recheck, retry: false) }
                    return
                }
                // Still none: the app is in front with no window of its own focused. If none of its windows
                // is on screen, go to where they are, like Cmd-Tab to an app on another macOS Space.
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                self.focusOutside = true
                // A full-screen app (a video between frames, a player's controls) often reports no focused window:
                // that's not a reason to go looking for its other windows on the desktop.
                if self.inFullscreenSpace { return }
                guard Date().timeIntervalSince(self.windowLostAt) > 0.8 else { return }
                let mine = self.model.windows.values.filter { $0.info.pid == pid }
                // Every window of it minimized, and the user switched to it (Cmd-Tab, a click on its Dock icon):
                // bring back the one minimized last, like opening it from the Dock.
                let asked = Date().timeIntervalSince(self.tap.lastAppSwitch) < 1.5 || Date().timeIntervalSince(self.tap.click.upAt) < 1
                if mine.isEmpty, asked, let (id, a) = self.away.filter({ $0.value.pid == pid }).max(by: { $0.value.since < $1.value.since }) {
                    return self.bringBack(id, a.el, pid: pid)
                }
                guard !mine.contains(where: { $0.workspace.map(self.model.isVisible) ?? false }),
                      let target = mine.min(by: { $0.id < $1.id }) else { return }
                self.osFocusReported(target.id, recheck: true)
            }
        }
    }

    private func osFocusReported(_ id: WindowID, recheck: Bool = false) {
        if let p = pendingFocus {
            // We just asked for a different window; ignore stale reports until it lands.
            if p.id == id || Date() > p.until { pendingFocus = nil } else { return }
        }
        guard let w = model.windows[id] else { focusOutside = true; return }
        if debug { log("focus: os reports \(id) \(w.info.app) '\(w.info.title)' on \(w.workspace?.name ?? "-") (model has \(model.focusedWindow?.id ?? 0), last \(lastFocused ?? 0))") }
        focusOutside = false
        // Right after a workspace switch, the windows we hide make macOS hand focus to a stand-in, often a window
        // on the other display. It is shown, so the check below wouldn't catch it: keep focus on this display
        // unless the user clicked or Cmd-Tabbed there since the switch.
        if id != model.focusedWindow?.id, let m = w.workspace?.monitorID, m != model.focusedMonitor.id,
           Date().timeIntervalSince(workspaceSwitchedAt) < 1,
           tap.lastAppSwitch < workspaceSwitchedAt, tap.click.upAt < workspaceSwitchedAt {
            if debug { log("focus: \(w.info.app) on another display right after a workspace switch; staying") }
            // Nothing was focused on this display (a popup there has the keyboard): nothing to take back.
            if yielded == model.focusedMonitor.id { return }
            return keepFocus()
        }
        // Focus jumped to a window on a workspace that isn't shown. Right after a window closed, minimized or
        // its app hid, that's macOS picking a stand-in (often the same app's window elsewhere): stay put.
        // (Scratchpad windows count as not shown: macOS picking one after a close must not pop it out.)
        if id != model.focusedWindow?.id, !(w.workspace.map(model.isVisible) ?? false) {
            if Date().timeIntervalSince(windowLostAt) < 0.8 { return keepFocus() }
            // An app brought itself forward (a dev server reloading it, a link opening, a background app) rather
            // than the user asking (Cmd-Tab, a click on its Dock icon or a notification): with
            // focus_on_window_activation smart (default), stay on this workspace.
            let asked = Date().timeIntervalSince(tap.lastAppSwitch) < 1.5 || Date().timeIntervalSince(tap.click.upAt) < 1
            if model.config.focusOnActivation != "focus", !asked {
                if debug { log("focus: \(w.info.app) activated on workspace \(w.workspace?.name ?? "scratchpad"); staying (focus_on_window_activation)") }
                return keepFocus()
            }
            // Not the user switching apps (no Cmd-Tab just now): most likely macOS picking a stand-in after a
            // minimize or close it hasn't reported yet. Look again once that's been seen, before leaving the workspace.
            if !recheck, model.focusedWindow != nil, Date().timeIntervalSince(tap.lastAppSwitch) > 1.5 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self.refreshOSFocus(recheck: true) }
                return
            }
        }
        yielded = nil
        lastFocused = id
        lastFocusedOn = w.workspace?.monitorID
        if id != model.focusedWindow?.id {
            model.osFocused(id)
            scheduleApply()
        }
    }

    /// Takes keyboard focus back from a window macOS focused off-screen: to the workspace's own window, or to
    /// Panespace when the workspace is empty, so typing never lands in a window the user can't see.
    private func keepFocus() {
        if debug { log("focus: ignoring macOS's stand-in focus on another workspace") }
        if inFullscreenSpace { return }  // the full-screen window has the keyboard; leave it there
        yielded = nil
        if model.focusedWindow == nil {
            lastFocused = nil
            focusHolder.take(model.focusedMonitor.id)
        } else {
            lastFocused = nil  // apply() focuses the model's window again
            scheduleApply()
        }
    }

    /// What the user's drag is doing to a window that went from `base` to `f`: true = resizing it by an edge or
    /// corner (the press was on its border and an edge on each axis stayed put), false = moving it (it travels
    /// with the pointer), nil = neither, e.g. a text or file drag while the window moved for another reason.
    private func dragKind(_ f: CGRect, from base: CGRect, down: CGPoint) -> Bool? {
        let sized = abs(f.width - base.width) > 1 || abs(f.height - base.height) > 1
        let keptX = abs(f.minX - base.minX) <= 1 || abs(f.maxX - base.maxX) <= 1
        let keptY = abs(f.minY - base.minY) <= 1 || abs(f.maxY - base.maxY) <= 1
        let onBorder = base.insetBy(dx: -12, dy: -12).contains(down) && !base.insetBy(dx: 8, dy: 8).contains(down)
        if sized, keptX, keptY, onBorder { return true }
        guard let cursor = CGEvent(source: nil)?.location,
              abs(f.minX - base.minX) > 1 || abs(f.minY - base.minY) > 1 else { return nil }
        // The grab point stays under the pointer, give or take notification lag and macOS keeping the title bar
        // below the menu bar.
        let dx = (cursor.x - down.x) - (f.minX - base.minX), dy = (cursor.y - down.y) - (f.minY - base.minY)
        return hypot(dx, dy) < 120 ? false : nil
    }

    /// The drag began in the top strip (title bar / tab bar) of one of this app's tiled windows: a tab tear-off,
    /// not a text, link or file drag from the window's content.
    private func dragStartedInTabStrip(of pid: pid_t) -> Bool {
        let down = tap.click.down
        return lastApplied.contains { id, r in
            guard r.contains(down), down.y - r.minY < 52, let el = elements[id] else { return false }
            var p: pid_t = 0
            AXUIElementGetPid(el, &p)
            return p == pid
        }
    }

    /// A neighbour won't go any smaller (its app has a minimum size), so the window can't be as big as it's being
    /// dragged: show where it will settle. Writing the frame back mid-drag fights the app's own live resize.
    private func clampLiveResize(_ id: WindowID, _ f: CGRect) {
        guard case .tiled(let r)? = model.placements()[id], f.width > r.width + 2 || f.height > r.height + 2 else {
            return dropPreview.show(nil)
        }
        dropPreview.show(r, radius: model.config.borderRadius)
    }

    /// A tiled window being dragged by its title bar, or a tab being torn off: show where it would land.
    private func windowDragged(to p: CGPoint) {
        guard tap.isMouseDown else { return dropPreview.show(nil) }
        if let id = dragged.first(where: { !$0.value && model.windows[$0.key]?.isFloating == false })?.key {
            showDrop(model.dropTarget(for: id, at: p))
        } else {
            showDrop(tearOff == nil ? nil : model.dropTarget(for: nil, at: p))
        }
    }

    private func showDrop(_ d: DropTarget?) {
        dropPreview.show(d?.preview, kind: d?.previewKind ?? .settle, radius: model.config.borderRadius)
    }

    private func mouseUp() {
        mouseUpPending = true
        if tap.click.dragged, let p = CGEvent(source: nil)?.location { release = (p, Date(), tearOff) }
        tearOff = nil
        dropPreview.show(nil)
        // Give the window server a beat to settle the final frames, then read them off the main thread.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [self] in
            let targets = dragged.keys.compactMap { id in elements[id].map { (id, $0) } }
            guard !targets.isEmpty else { return dragEnded([:]) }
            eventQueue.async { [weak self] in
                var frames: [WindowID: CGRect] = [:]
                for (id, el) in targets { frames[id] = el.frame }
                DispatchQueue.main.async { self?.dragEnded(frames) }
            }
        }
    }

    private func dragEnded(_ frames: [WindowID: CGRect]) {
        mouseUpPending = false
        liveResize = nil
        let cursor = CGEvent(source: nil)?.location
        for (id, resized) in dragged {
            guard let w = model.windows[id], let f = frames[id] else { continue }
            if w.isFloating {
                model.floatingWindowDropped(id, frame: f)
                continue
            }
            unsure.insert(id)
            if resized {
                model.userResized(id, from: seenFrame[id], to: f)
                seenFrame[id] = f
            } else if let c = cursor {
                model.userDropped(id, at: c)
            }
            lastApplied[id] = nil
            appliedSize[id] = nil
        }
        dragged.removeAll()
        refreshOSFocus()
        scheduleApply()
        startSync()  // anything deferred while the button was down
    }

    private func mouseMoved(_ p: CGPoint) {
        guard !tap.isMouseDown, Date().timeIntervalSince(lastMouseMove) > 0.05 else { return }
        lastMouseMove = Date()
        // Over a full-screen video the tiles underneath aren't there to hover.
        if spaces.activeIsFullscreen || Date() < fullscreenGuardUntil { return }
        // Per-display workspaces: the display under the pointer is the focused one, empty or not.
        if model.pointerEntered(p) {
            workspaceSwitchedAt = Date()
            yielded = nil
            // Focusing this display's window raises it. Over it there may be the very thing the user came for: a
            // dialog (it takes the focus instead) or a popup Panespace doesn't manage (nothing is focused, so it
            // stays in front with the keyboard).
            let m = model.focusedMonitor
            switch windowAbove(model.focusedWindow, on: m, in: screenList(), panels: true) {
            case .float(let id):
                if debug { log("focus: pointer on display \(m.id); floating \(id) is over its tiles and takes the focus") }
                model.osFocused(id)
            case .unmanaged:
                if debug { log("focus: pointer on display \(m.id); an unmanaged window is over its tiles, leaving focus alone") }
                yielded = m.id
                focusOutside = true
            case nil: break
            }
            apply(warp: false)
            return
        }
        guard model.config.focusFollowsMouse else { return }
        guard let w = model.window(at: p), w.id != model.focusedWindow?.id else { return }
        let list = screenList()
        // Something not tiled may be on top of that tile (a webcam overlay, a recorder's HUD, a picture-in-
        // picture, a floating panel): the pointer is on that, not on the tile, so leave focus where it is.
        guard topWindow(at: p, in: list) == w.id else { return }
        // Only between tiles: focusing raises the window, so hovering in and out of a floating window would
        // flip it above and below the tile under it. Floating windows take focus on click.
        if w.isFloating || model.focusedWindow?.isFloating == true { return }
        // Same for a dialog or popup lying across this tile with the pointer beside it: raised, the tile would
        // cover it.
        if let m = model.monitor(containing: p), windowAbove(w, on: m, in: list, panels: false) != nil { return }
        yielded = nil
        model.osFocused(w.id)
        apply(warp: false)
    }

    /// Every window on screen, front to back. One local call to the window server; no app is asked.
    private func screenList() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    private enum Above { case float(WindowID), unmanaged }

    /// The front-most window that focusing `target` (nil: the empty workspace on `m`) would cover: in front of it,
    /// overlapping it, and not a tile. Either a window Panespace floats, or one it doesn't manage (an app's popup,
    /// a system prompt). `panels`: also an above-everything panel of the active app anywhere on `m`, which
    /// can't be covered but closes when its app stops being the active one.
    private func windowAbove(_ target: WindowNode?, on m: Monitor, in list: [[String: Any]], panels: Bool) -> Above? {
        let me = getpid()
        let front = panels ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let area = target.map { $0.isFloating ? ($0.floatingFrame ?? $0.rect) : (lastApplied[$0.id] ?? $0.rect) } ?? m.frame
        for info in list {  // front to back
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }
            if id == target?.id { return nil }
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            // Slivers don't count: a window parked in a corner, a neighbour's shadow, a status item.
            let i = r.intersection(layer == 0 ? area : m.frame)
            guard !i.isNull, i.width >= 48, i.height >= 48 else { continue }
            if layer != 0 {
                if pid == front, !coversDisplay(r) { return .unmanaged }
                continue
            }
            guard let w = model.windows[id] else { return .unmanaged }
            if w.isFloating, let ws = w.workspace, ws.monitorID == m.id, model.isVisible(ws) { return .float(id) }
        }
        return nil
    }

    /// The front-most window under `p` that the user can see, other than Panespace's own (borders, previews).
    private func topWindow(at p: CGPoint, in list: [[String: Any]]) -> WindowID? {
        let me = getpid()
        for info in list {  // front to back
            guard (info[kCGWindowOwnerPID as String] as? pid_t) != me,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
                  let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.width > 2, r.height > 2, r.contains(p) else { continue }
            // A click-through layer over a whole display (a recorder's annotation layer, a screen dimmer) isn't
            // something the pointer is on.
            if (info[kCGWindowLayer as String] as? Int ?? 0) != 0, coversDisplay(r) { continue }
            return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        }
        return nil
    }

    private var screensWork: DispatchWorkItem?

    /// Displays report several changes while one is plugged in or wakes: act once they've settled.
    private func screensChanged() {
        screensWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.screensSettled() }
        screensWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func screensSettled() {
        model.setMonitors(Screens.read())
        Vsync.shared.displaysChanged()
        lastApplied.removeAll()
        appliedSize.removeAll()
        seenFrame.removeAll()
        // Hidden ones are hidden again on the new geometry. Ones whose workspace is shown now (it took the place of
        // one that went back to its display) stay marked, so they're brought out of the corner.
        hiddenByUs = hiddenByUs.filter { id in model.windows[id]?.workspace.map(model.isVisible) == true }
        instantNext = true
        shownOn.removeAll()
        requestSync(.all)
        scheduleApply()
    }

    // MARK: floating_modifier drags

    private struct ModDrag {
        let id: WindowID
        let el: AXUIElement
        let resize: Bool
        let floating: Bool
        let start: CGPoint
        let startFrame: CGRect
        /// Resize moves the edges nearest to where the drag started.
        let leftEdge: Bool
        let topEdge: Bool
    }

    private func modDragBegan(at p: CGPoint, resize: Bool) {
        border.hide()  // also keeps the AX hit test below from landing on our own overlay
        modDragGeneration += 1
        let generation = modDragGeneration
        // The AX hit test asks the app under the cursor, so it runs off the main thread. It must never reach our
        // own process (menu bar item), so only inside work areas.
        let inWorkArea = model.monitors.contains { $0.visibleFrame.contains(p) }
        eventQueue.async { [weak self] in
            let hit = inWorkArea ? WindowManager.axWindow(at: p) : nil
            DispatchQueue.main.async {
                guard let self, generation == self.modDragGeneration else { return }  // the drag already ended
                self.startModDrag(at: p, resize: resize, hit: hit)
            }
        }
    }

    private func startModDrag(at p: CGPoint, resize: Bool, hit: (id: WindowID, frame: CGRect?)?) {
        // Floating before tiled, as the user sees them, when the hit test found nothing of ours.
        let target = hit.flatMap { model.windows[$0.id] != nil ? $0 : nil } ?? model.window(at: p).map { (id: $0.id, frame: nil) }
        if debug { log("modDrag begin at \(p) resize=\(resize) → \(target.map { "\($0.id)" } ?? "no window")") }
        guard let (id, axFrame) = target, let w = model.windows[id], let el = elements[id],
              let frame = w.isFloating ? axFrame ?? w.floatingFrame : lastApplied[id] ?? w.rect else { return }
        if id != model.focusedWindow?.id {
            model.osFocused(id)
            apply(warp: false)
        }
        modDrag = ModDrag(id: id, el: el, resize: resize, floating: w.isFloating, start: p, startFrame: frame,
                          leftEdge: p.x < frame.midX, topEdge: p.y < frame.midY)
        border.hide()
    }

    private func modDragMoved(to p: CGPoint) {
        guard let d = modDrag else { return }
        let (dx, dy) = (p.x - d.start.x, p.y - d.start.y)
        var f = d.startFrame
        guard d.resize else {
            let origin = CGPoint(x: f.minX + dx, y: f.minY + dy)
            axQueue.async { d.el.setPosition(origin) }
            if !d.floating { showDrop(model.dropTarget(for: d.id, at: p)) }
            return
        }
        let (minW, minH): (CGFloat, CGFloat) = (120, 80)
        if d.leftEdge {
            f.origin.x = min(f.minX + dx, f.maxX - minW)
            f.size.width = d.startFrame.maxX - f.minX
        } else {
            f.size.width = max(minW, f.width + dx)
        }
        if d.topEdge {
            f.origin.y = min(f.minY + dy, f.maxY - minH)
            f.size.height = d.startFrame.maxY - f.minY
        } else {
            f.size.height = max(minH, f.height + dy)
        }
        if d.floating {
            let frame = f
            axQueue.async { d.el.setFrame(frame) }
        } else {
            // Tiled: turn the dragged edges into split weights and re-layout live.
            model.userResized(d.id, to: f)
            liveApply()
        }
    }

    /// Re-tiles during a drag, at most one batch of writes in flight, so slow apps can't pile up a backlog.
    /// The window under the user's resize is left alone; writing to it would fight the drag.
    private func liveApply() {
        guard !liveApplyBusy else { return liveApplyAgain = true }
        liveApplyBusy = true
        apply(warp: false, leave: liveResize, animate: false)
        axQueue.async {
            DispatchQueue.main.async { [self] in
                liveApplyBusy = false
                let again = liveApplyAgain
                liveApplyAgain = false
                if again, tap.isMouseDown || mouseUpPending || modDrag != nil { liveApply() }  // else mouse-up applies
            }
        }
    }

    private func modDragEnded(at p: CGPoint) {
        modDragGeneration += 1
        // No window was grabbed (empty space, or let go before the hit test came back): still resume what the
        // press held back.
        guard let d = modDrag else { scheduleApply(); return startSync() }
        modDragMoved(to: p)
        modDrag = nil
        dropPreview.show(nil)
        dragged.removeAll()  // our own frame writes during the drag aren't user drags
        if d.floating {
            axQueue.async { [weak self] in
                guard let f = d.el.frame else { return }
                DispatchQueue.main.async {
                    self?.model.floatingWindowDropped(d.id, frame: f)
                    self?.scheduleApply()
                }
            }
        } else if !d.resize {
            model.userDropped(d.id, at: p)  // swap with the window underneath, or snap back
            lastApplied[d.id] = nil
        }
        scheduleApply()
        startSync()
    }

    /// Topmost window under `p` and its frame, by AX hit test. Blocks on the app, so never on the main thread.
    private static func axWindow(at p: CGPoint) -> (id: WindowID, frame: CGRect?)? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &hit) == .success,
              let hit, let win = hit.role == kAXWindowRole ? hit : hit.element(kAXWindowAttribute),
              let id = win.windowID else { return nil }
        return (id, win.frame)
    }

    // MARK: Window discovery

    private enum SyncScope {
        case apps(Set<pid_t>), all

        func union(_ o: SyncScope?) -> SyncScope {
            switch (self, o) {
            case (.all, _), (_, .all?): return .all
            case (.apps(let a), .apps(let b)?): return .apps(a.union(b))
            case (_, nil): return self
            }
        }

        func contains(_ pid: pid_t) -> Bool {
            if case .apps(let s) = self { return s.contains(pid) }
            return true
        }
    }

    private struct SyncResult {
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
        var server: [WindowID: Bool]?  // window → on screen; nil when the window server didn't answer
        var newTrackers: [pid_t: AppTracker] = [:]
        /// Background native tab → the selected tab of its group, shown in its place.
        var tabs: [WindowID: WindowID] = [:]
        /// New windows listed but not on screen yet → their app.
        var offscreen: [WindowID: pid_t] = [:]
    }

    private struct Seen {
        let el: AXUIElement
        let pid: pid_t
        let info: WindowInfo?  // nil for windows the model already knew when the scan started
        let kind: WindowKind
        var frame: CGRect? = nil  // new windows only, read here so the main thread never asks the app
    }

    func scheduleApply() {
        guard !applyQueued else { return }
        applyQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, holdApplyUntil.timeIntervalSinceNow)) { [self] in
            applyQueued = false
            if tap.isMouseDown || modDrag != nil || swipe != nil { return }  // never fight a drag or swipe; their end applies
            apply()
        }
    }

    private func requestSync(_ scope: SyncScope) {
        syncScope = scope.union(syncScope)
        startSync()
    }

    /// Enumerates windows of the apps in scope off the main thread (one thread per app), then diffs on main.
    private func startSync() {
        guard !syncInFlight, let scope = syncScope, !tap.isMouseDown, modDrag == nil else { return }
        syncScope = nil
        syncInFlight = true
        let me = getpid()
        let regular = { (a: NSRunningApplication) in
            a.activationPolicy == .regular && a.processIdentifier != me && !a.isTerminated
        }
        let candidates: [NSRunningApplication]
        var goneApps = Set<pid_t>()
        switch scope {
        case .all:
            candidates = NSWorkspace.shared.runningApplications.filter(regular)
            let live = Set(candidates.map(\.processIdentifier))
            for pid in Set(trackers.keys).union(pids.values) where !live.contains(pid) {
                trackers[pid] = nil
                goneApps.insert(pid)
            }
        case .apps(let set):
            candidates = set.compactMap { NSRunningApplication(processIdentifier: $0) }.filter(regular)
            for pid in set where !candidates.contains(where: { $0.processIdentifier == pid }) {
                trackers[pid] = nil
                goneApps.insert(pid)
            }
        }
        let existing = trackers
        let known = model.windows.mapValues(\.isFloating)
        let knownAway = Set(away.keys)
        // In a full-screen Space (or sliding to one) every desktop window is off screen: that says nothing.
        let offscreenMeansHidden = !spaces.activeIsFullscreen && Date() >= spaceSettleUntil
        let refcon = refcon
        let started = DispatchTime.now().uptimeNanoseconds
        syncQueue.async { [weak self] in
            // An empty snapshot means the window server isn't answering (e.g. after wake); don't drop everything.
            let server = windowServerSnapshot()
            let lock = NSLock()
            var result = SyncResult()
            result.goneApps = goneApps
            result.server = server.isEmpty ? nil : server.mapValues(\.onscreen)
            DispatchQueue.concurrentPerform(iterations: candidates.count) { i in
                let app = candidates[i]
                let pid = app.processIdentifier
                if app.isHidden {
                    lock.withLock { _ = result.hiddenPids.insert(pid) }
                    return
                }
                guard let t = existing[pid] ?? AppTracker(app, refcon: refcon),
                      let windows = t.element.windowsIfAvailable else {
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
                for w in windows {
                    guard let id = w.windowID, server.isEmpty || server[id] != nil else { continue }
                    // Some apps restore their windows (after a reboot, say) still flagged minimized while plainly on
                    // screen: the window server has the last word, or they'd sit untiled over everything.
                    // Only for windows not yet in the layout: one being minimized is still on screen for the length
                    // of the animation, and must leave the layout right away.
                    let minimized = w.isMinimized && (known[id] != nil || server[id]?.onscreen != true)
                    if !minimized, w.isFullScreen {  // on its own Space, outside the layout
                        localFullscreen.append(id)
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
                var localOffscreen: [WindowID] = []
                let offscreen = server.isEmpty ? [] : listed.filter { server[$0.id]?.onscreen == false }
                if !offscreen.isEmpty {
                    let shown = listed.filter { server[$0.id]?.onscreen == true }.compactMap { s in s.el.frame.map { (s.id, $0) } }
                    for (w, id) in offscreen {
                        if let f = w.frame, let sibling = shown.first(where: { sameFrame($0.1, f) }) {
                            localTabs[id] = sibling.0
                        } else if known[id] == nil {
                            localOffscreen.append(id)  // not shown yet (still opening), or a stray hidden window
                        } else if offscreenMeansHidden {
                            // Its app took it off screen but keeps it listed (closed to the tray, say): it's
                            // counted as missing, and after a few looks gives its tile back.
                            localOffscreen.append(id)
                        }
                    }
                }
                for (w, id) in listed {
                    if localTabs[id] != nil || localOffscreen.contains(id) { continue }
                    if let floating = known[id] {
                        local[id] = Seen(el: w, pid: pid, info: nil, kind: floating ? .float : .tile)
                        continue
                    }
                    let kind = classify(w, bundleID: bundle, layer: server[id]?.layer)
                    guard kind != .ignore else { continue }
                    t.watch(w, id: id, refcon: refcon)
                    local[id] = Seen(el: w, pid: pid, info: WindowInfo(app: name, bundleID: bundle, title: w.title, pid: pid),
                                     kind: kind, frame: w.frame)
                }
                lock.withLock {
                    result.seen.merge(local) { a, _ in a }
                    result.minimized.formUnion(localMinimized)
                    result.fullscreen.formUnion(localFullscreen)
                    result.minimizedNew.merge(localMinimizedNew) { a, _ in a }
                    result.tabs.merge(localTabs) { a, _ in a }
                    for id in localOffscreen { result.offscreen[id] = pid }
                    if existing[pid] == nil { result.newTrackers[pid] = t }
                }
            }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
            DispatchQueue.main.async {
                guard let self else { return }
                self.stats.sync(ms)
                if self.debug {
                    log(String(format: "sync %@ %d windows in %.2f ms (off main), unanswered: %@", "\(scope)",
                               result.seen.count, ms, "\(result.failedPids)"))
                }
                self.finishSync(scope, result)
            }
        }
    }

    private func finishSync(_ scope: SyncScope, _ r: SyncResult) {
        syncInFlight = false
        let seen = r.seen
        for (id, m) in r.minimizedNew where away[id] == nil && model.windows[id] == nil {
            away[id] = (m.info, m.el, m.info.pid, model.focusedWorkspace.name, .distantPast)
        }
        for (pid, t) in r.newTrackers where trackers[pid] == nil { trackers[pid] = t }
        for id in seen.keys { missing[id] = nil }
        // The user picked another native tab: the newly selected one takes the old one's tile.
        for (old, new) in r.tabs where model.windows[old] != nil {
            if model.windows[new] == nil, let info = seen[new]?.info {
                model.replaceWindow(old, with: new, info: info)
                rulesRun[new] = rulesRun[old]  // the same window to the user: its rules already ran
                unsure.insert(new)
                if lastFocused == old { lastFocused = new }
            }
            forget(old)  // a tab dragged onto another window: that window already has its own tile
        }
        // Windows listed before they're shown: look once more shortly instead of waiting for the next sweep.
        let fresh = r.offscreen.filter { offscreenSeen.insert($0.key).inserted }
        if !fresh.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.requestSync(.apps(Set(fresh.values))) }
        }
        if let s = r.server { offscreenSeen = offscreenSeen.filter { s[$0] != nil } }
        for id in Array(model.windows.keys) where seen[id] == nil && r.tabs[id] == nil {
            guard let pid = pids[id], scope.contains(pid) || r.goneApps.contains(pid) else { continue }
            if r.failedPids.contains(pid) { continue }  // app didn't answer this time; nothing changed
            // Gone from its app's list and either unknown to the window server or still on screen
            // (playing its close animation): closed. Off screen means another Space: wait (below).
            var gone = r.goneApps.contains(pid) || r.server.map { $0[id] ?? true } ?? false
            // A busy app (Creative Cloud installing, an Electron app mid-reload) can answer with no windows at all
            // while they're plainly on screen: a glitch, not every window closing at once. Wait for the window
            // server to drop them (the 2-second watch rescans the app when it does) or for a few more answers.
            if gone, !r.goneApps.contains(pid), r.emptyPids.contains(pid), r.server?[id] == true,
               (missing[id] ?? 0) < 3 {
                gone = false
            }
            // Still in its app's list, so not closed, though on screen: going into full screen (the user is on, or
            // sliding to, its Space) or being minimized (the Dock animation). Checked before `gone`.
            if !r.goneApps.contains(pid), r.fullscreen.contains(id) {
                // Gone into macOS full screen (a video, a game): out of the layout until it leaves, then back in
                // its tile with the focus. Not "minimized": the switcher goes to it rather than restoring it.
                enteredFullscreen(id, pid: pid)
            } else if !r.goneApps.contains(pid), r.minimized.contains(id) {
                if let w = model.windows[id], let el = elements[id] {
                    away[id] = (w.info, el, pid, w.workspace?.name ?? model.focusedWorkspace.name, Date())
                }
                park(id)
                forget(id)
            } else if gone {
                // The window server still has it (closing, or the app answered with an empty list after a
                // lock or wake): remember its workspace for when it's listed again; dropped once the server
                // forgets the ID. Unknown to the server: really closed, nothing to remember (IDs get reused).
                if r.server?[id] != nil { park(id) }
                forget(id)
            } else if r.hiddenPids.contains(pid) {
                if let w = model.windows[id], let el = elements[id] {
                    away[id] = (w.info, el, pid, w.workspace?.name ?? model.focusedWorkspace.name, Date())
                }
                park(id)
                forget(id)
            } else {
                // Still exists but unlisted: a glitch or another macOS Space. Give it a few syncs.
                missing[id, default: 0] += 1
                if missing[id]! >= 3 {
                    park(id)
                    forget(id)
                }
            }
        }
        if let s = r.server {
            for id in parked.keys where s[id] == nil { parked[id] = nil }
            for id in away.keys where s[id] == nil { away[id] = nil }  // closed while minimized
            for id in fullscreenAway.keys where s[id] == nil { fullscreenAway[id] = nil }  // closed in full screen
        }

        // Restored windows keep their saved order; new ones follow by ID.
        var saved: [WindowID: (Int, Session.Entry)] = [:]
        if let s = restoring {
            for (i, e) in s.windows.enumerated() { saved[e.id] = (i, e) }
        }
        var added: [WindowID] = []
        let focusBefore = model.focusedWindow?.id
        let order = seen.keys.sorted { (saved[$0]?.0 ?? Int.max, $0) < (saved[$1]?.0 ?? Int.max, $1) }
        for id in order {
            let s = seen[id]!
            elements[id] = s.el
            pids[id] = s.pid
            guard model.windows[id] == nil, let info = s.info, !nativeFullscreen.contains(id) else { continue }
            // Born covering a whole display, menu bar and all, with no title: an app's own full-screen window
            // (WebKit puts a fullscreen video in one, then takes it into macOS full screen). Tiling it would break
            // that, so leave it alone; if it ever shrinks to a normal window, a later scan picks it up.
            if let f = s.frame, coversDisplay(f) {
                // On its way out of macOS full screen (still at full size): not the app's own full screen. Wait for
                // a later look instead of leaving it alone for good.
                if fullscreenAway[id] != nil { continue }
                if fullscreenSkipped.insert(id).inserted { log("full screen: leaving \(info.app)'s full-screen window alone") }
                continue
            }
            away[id] = nil
            fullscreenAway[id] = nil
            if let p = parked.removeValue(forKey: id), Date() < p.until {
                model.addWindow(id, info: info, floating: p.floating, frame: nil, workspaceName: p.workspace,
                                near: p.spot?.neighbor, before: p.spot?.before ?? false)
                if let f = p.frame { model.restoreFloatingFrame(id, f) }
                if let fw = focusWhenBack, fw.id == id {
                    focusWhenBack = nil
                    if Date() < fw.until {
                        model.osFocused(id)
                        lastFocused = nil
                    }
                }
                markRulesRun(id)  // back from minimized or hidden: its rules ran when it first appeared
                continue
            }
            if let e = saved[id]?.1, e.bundle == info.bundleID {
                model.addWindow(id, info: info, floating: e.floating, frame: nil,
                                workspaceName: e.workspace ?? model.focusedWorkspace.name)
                if e.workspace == nil { model.run("move scratchpad", on: id) }
                markRulesRun(id)  // rules already ran in the previous session
                continue
            }
            // A tab just torn off its window by dragging: where it was let go, not the focused workspace.
            if s.kind != .float, let r = release, Date().timeIntervalSince(r.at) < 2,
               r.pid == s.pid || (s.frame?.insetBy(dx: -24, dy: -24).contains(r.point) ?? false) {
                release = nil
                model.addTornOffWindow(id, info: info, at: r.point)
                if debug { log("torn-off window \(id) (\(info.app)) placed at \(r.point)") }
            } else {
                model.addWindow(id, info: info, floating: s.kind == .float, frame: s.frame, useMonitorOfFrame: startup)
            }
            added.append(id)
            unsure.insert(id)  // it glides in from wherever the app opened it
        }
        if startup, case .all = scope {
            startup = false
            lastFocused = nil
            if let s = restoring, !commandedDuringStartup { model.restoreFocus(workspace: s.focused) }
            restoring = nil
        }
        for id in added { runRules(id) }
        // A new floating window doesn't take the keyboard by itself: an autocomplete list or a tool panel
        // would steal it from the editor. If macOS really focused it, refreshOSFocus (below) follows.
        // A dialog from another app (System Settings, a permission prompt, a background app asking something) is
        // different: it's what the user has to answer, and macOS may have opened it under the active app's
        // windows. It takes the focus, which brings it to the front.
        if !added.isEmpty, let before = focusBefore, model.windows[before] != nil,
           let now = model.focusedWindow, added.contains(now.id), now.isFloating, pids[now.id] == pids[before] {
            if debug { log("focus: new floating \(now.id) doesn't take focus; back to \(before) (front pid \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0), its pid \(pids[now.id] ?? 0))") }
            model.osFocused(before)
        }
        for id in fullscreenOnReturn where model.windows[id] != nil {
            fullscreenOnReturn.remove(id)
            model.osFocused(id)
            model.run("zoom enable", on: id)
        }
        if !added.isEmpty { refreshOSFocus() }
        scheduleApply()
        startSync()
    }

    /// A window that comes back (restored session, unminimized, unhidden) already had its rules: a later title
    /// change must not run them again (a `move to workspace` rule would yank it back from where the user put it).
    private func markRulesRun(_ id: WindowID) {
        guard let w = model.windows[id] else { return }
        rulesRun[id, default: []].formUnion(model.config.rules.indices.filter { model.config.rules[$0].criteria.matches(w) })
    }

    /// Runs the `for_window` rules that match the window and haven't run for it yet.
    private func runRules(_ id: WindowID) {
        for (i, rule) in model.config.rules.enumerated() where !(rulesRun[id]?.contains(i) ?? false) {
            guard let w = model.windows[id], rule.criteria.matches(w) else { continue }
            rulesRun[id, default: []].insert(i)
            perform(model.run(rule.command, on: id).effects)
        }
        scheduleApply()
    }

    private func park(_ id: WindowID, for seconds: TimeInterval = .infinity) {
        guard let w = model.windows[id], let ws = w.workspace else { return }
        parked[id] = (ws.name, w.isFloating, w.isFloating ? w.floatingFrame : nil, model.tileSpot(id),
                      Date().addingTimeInterval(seconds))
        windowLostAt = Date()
    }

    private func forget(_ id: WindowID) {
        model.removeWindow(id)
        if let pid = pids[id] { trackers[pid]?.unwatch(id) }
        elements[id] = nil
        pids[id] = nil
        hiddenByUs.remove(id)
        lastApplied[id] = nil
        appliedSize[id] = nil
        reappliedAt[id] = nil
        fights[id] = nil
        rulesRun[id] = nil
        missing[id] = nil
        dragged[id] = nil
        seenFrame[id] = nil
        animating.remove(id)
        appFullscreen[id] = nil
        settling[id] = nil
        unsure.remove(id)
        liveFrames[id] = nil
        if liveResize == id { liveResize = nil }
        if lastFocused == id { lastFocused = nil }
    }

    // MARK: Apply

    private enum Action {
        /// `from` = the frame we last gave it, to order the writes so its edges never overshoot.
        case frame(CGRect, positionOnly: Bool, from: CGRect?)
        case center(in: CGRect)
        case hide(MonitorID, knownWidth: CGFloat?, readFrame: Bool)
    }

    private struct Job {
        let id: WindowID
        let el: AXUIElement
        let action: Action
    }

    /// Makes the real windows match the model. Bookkeeping happens here on main; the AX writes and the
    /// focus change are queued in order on `axQueue`, so the main thread never waits for an app.
    /// Animated layouts glide (`Animator`); `animate: false` (live drags) and display changes jump.
    private func apply(warp: Bool = true, leave: WindowID? = nil, animate: Bool = true) {
        doing("layout")
        let placements = model.placements()
        let fallback = model.focusedMonitor.visibleFrame
        let animated = animate && leave == nil && model.config.animations && model.config.animationDuration > 0
            && !startup && !instantNext && modDrag == nil && !tap.isMouseDown
        instantNext = false
        let slides = workspaceSlides(animated: animated)
        /// Where a window that stays on screen starts its glide.
        func origin(_ id: WindowID) -> Start {
            if animating.contains(id) { return .live(lastApplied[id]) }
            if let last = lastApplied[id], !unsure.contains(id) { return .at(last) }
            return .current
        }
        var show: [pid_t: [Job]] = [:]
        var hide: [pid_t: [Job]] = [:]
        /// Still sliding out from the animation in flight: parked by this layout if it replaces that animation.
        var leaving: [pid_t: [Job]] = [:]
        var moves: [Move] = []
        // In flight already and still headed the same way: only moved again if this layout restarts the animation.
        var carried: [Move] = []
        for (id, p) in placements {
            guard let el = elements[id], let pid = pids[id], let w = model.windows[id] else { continue }
            let wasHidden = hiddenByUs.contains(id)
            switch p {
            case .tiled(let r):
                if id == leave { continue }
                if let f = appFullscreen[id] {
                    // Its app's own full screen: leave it, but bring it back if its workspace was hidden meanwhile.
                    if wasHidden {
                        show[pid, default: []].append(Job(id: id, el: el, action: .frame(f, positionOnly: false, from: nil)))
                        hiddenByUs.remove(id)
                    }
                    continue
                }
                let unchanged = lastApplied[id] == r && !wasHidden
                if unchanged && !animating.contains(id) { continue }
                if animated {
                    var m = Move(id: id, el: el, pid: pid, start: origin(id), to: r)
                    if wasHidden && animating.contains(id) {
                        m.start = .live(nil)  // a swipe already brought it on screen, moving with the fingers
                    } else if wasHidden {  // its workspace just came on screen: slide in, or just appear
                        let s = slides[w.workspace?.monitorID ?? 0]
                        m.start = .at(s.map { r.offsetBy(dx: $0.enter.dx, dy: $0.enter.dy) } ?? r)
                        // Parked at its tile's size: the first frame moves it straight from the corner. Only a
                        // size change needs putting it at the start first (3 AX calls before anything moves).
                        m.jump = appliedSize[id] != r.size
                    }
                    if unchanged { carried.append(m) } else { moves.append(m) }
                } else {
                    show[pid, default: []].append(Job(id: id, el: el, action: .frame(r, positionOnly: appliedSize[id] == r.size,
                                                                                      from: wasHidden ? nil : lastApplied[id])))
                }
                unsure.remove(id)
                lastApplied[id] = r
                appliedSize[id] = r.size
                hiddenByUs.remove(id)
            case .floating(let f, let dirty):
                let inFlight = animating.contains(id)
                if !dirty && !wasHidden && !inFlight { continue }
                if animated, !dirty, !wasHidden, let f, inFlight {
                    carried.append(Move(id: id, el: el, pid: pid, start: .live(nil), to: f))  // e.g. moved by a swipe
                    continue
                }
                if animated, wasHidden, let f, inFlight {
                    moves.append(Move(id: id, el: el, pid: pid, start: .live(nil), to: f))
                } else if animated, wasHidden, let f, let s = slides[w.workspace?.monitorID ?? 0] {
                    moves.append(Move(id: id, el: el, pid: pid, start: .at(f.offsetBy(dx: s.enter.dx, dy: s.enter.dy)), to: f,
                                      jump: appliedSize[id] != f.size))
                } else {
                    show[pid, default: []].append(Job(id: id, el: el, action: f.map { .frame($0, positionOnly: false, from: nil) } ?? .center(in: fallback)))
                }
                hiddenByUs.remove(id)
                model.clearDirty(id)
            case .hidden(let mid):
                if wasHidden {
                    // A swipe that didn't land here pulled it on screen: back where it waited, then parked.
                    if animated, animating.contains(id), let home = swipeHomes[id] {
                        moves.append(Move(id: id, el: el, pid: pid, start: .live(nil), to: home, park: mid,
                                          parkWidth: appliedSize[id]?.width))
                    } else if animating.contains(id) {
                        leaving[pid, default: []].append(Job(id: id, el: el, action: .hide(mid, knownWidth: appliedSize[id]?.width,
                                                                                          readFrame: false)))
                    }
                    continue
                }
                if animated, let s = slides[mid] {  // its workspace was switched away: slide out, then park
                    // A floating window's real frame is its home, unless it's mid-flight (still sliding in).
                    let inFlight = animating.contains(id)
                    var m = Move(id: id, el: el, pid: pid, start: w.isFloating && !inFlight ? .current : origin(id), by: s.exit)
                    if w.isFloating, inFlight { m.start = .live(w.floatingFrame) }
                    m.park = mid
                    m.parkWidth = appliedSize[id]?.width
                    m.readFrame = w.isFloating && !inFlight
                    moves.append(m)
                } else {
                    hide[pid, default: []].append(Job(id: id, el: el, action: .hide(mid, knownWidth: appliedSize[id]?.width,
                                                                                     readFrame: w.isFloating && !animating.contains(id))))
                }
                hiddenByUs.insert(id)
                lastApplied[id] = nil
            }
        }
        swipeHomes = [:]
        // Anything else to write replaces the running animation, so it has to carry that one's windows on;
        // otherwise the running animation is left to finish delivering them.
        // A finished swipe left windows where the fingers did: nothing else delivers them, so always restart.
        let restart = !moves.isEmpty || !show.isEmpty || !hide.isEmpty || swipeJustEnded
        swipeJustEnded = false
        if restart {
            moves += carried
            for (pid, jobs) in leaving { hide[pid, default: []] += jobs }
        }

        var focusJob: (pid: pid_t, id: WindowID, el: AXUIElement, gen: Int)?
        let mates = model.focusedWindow.map { model.tabMates($0.id).compactMap { elements[$0] } } ?? []
        // In a full-screen Space (a video, a game), focusing a desktop window would make macOS leave it: leave focus
        // to macOS there; it reports the right window when the user comes back. Only looked up when it matters.
        if yielded != model.focusedMonitor.id { yielded = nil }
        if yielded != nil {
            // A popup over this display's tiles has the keyboard: focusing a tile would cover it or close it.
        } else if let f = model.focusedWindow {
            let on = model.focusedMonitor.id
            if f.id != lastFocused || on != lastFocusedOn, let el = elements[f.id], let pid = pids[f.id],
               userAsked || !inFullscreenSpaceNow {
                focusHolder.release()
                lastFocused = f.id
                lastFocusedOn = on
                pendingFocus = (f.id, Date().addingTimeInterval(0.6))
                focusJob = (pid, f.id, el, focusGeneration.increment())
                if debug { log("focus: job → \(f.id) \(f.info.app) '\(f.info.title)'") }
                focusOutside = false
            }
        } else if lastFocused != nil || focusHolder.monitor != model.focusedMonitor.id,
                  userAsked || !inFullscreenSpaceNow {
            // Empty workspace: take keyboard focus away from windows that are now parked off-screen, and bring the
            // menu bar to this display (also when moving from one empty display to another).
            lastFocused = nil
            _ = focusGeneration.increment()
            focusHolder.take(model.focusedMonitor.id)
            focusOutside = false
        }

        if restart || focusJob != nil {
            let monitors = model.monitors
            let generation = focusGeneration
            let queue = axQueue
            // Where the shown windows are headed, to know when they've actually arrived.
            var arriving: [WindowID: CGPoint] = [:]
            if model.config.smoothLayout && !hide.isEmpty {
                for job in show.values.joined() {
                    if case .frame(let r, _, _) = job.action { arriving[job.id] = r.origin }
                }
            }
            let gen = restart ? animGeneration.increment() : animGeneration.value
            if restart { animating = Set(moves.map(\.id)) }
            let (duration, anims, store) = (model.config.animationDuration, animGeneration, liveFrames)
            let moving = moves.map(\.id)
            let debug = self.debug
            let queued = CACurrentMediaTime()
            let (askedAt, stats) = (commandAt, self.stats)
            axQueue.async { [weak self] in
                let waited = CACurrentMediaTime() - queued
                func focus() {
                    // Superseded (another focus, or a click) before it ran: a late focus would steal the keyboard.
                    guard let fj = focusJob, generation.value == fj.gen else { return }
                    for el in mates { el.perform(kAXRaiseAction) }  // the rest of its tab, under it
                    Focus.focus(pid: fj.pid, windowID: fj.id, element: fj.el) { generation.value == fj.gen }
                    // Tahoe sometimes leaves another app's window on top; raise once more unless focus moved on.
                    queue.asyncAfter(deadline: .now() + 0.12) {
                        if generation.value == fj.gen { fj.el.perform(kAXRaiseAction) }
                    }
                }
                // While gliding, focus alongside the first frames: keys go to the new window now, and the
                // animation doesn't wait for the focus change to start.
                if !moves.isEmpty { WindowManager.focusQueue.async(execute: focus) }
                var written = WindowManager.write(show, monitors: monitors)
                let shownAt = CACurrentMediaTime()
                // Park the old workspace only once the new one is really on screen; otherwise apps that are slow
                // to move (tens of ms) leave a frame of bare desktop in between: the "flicker".
                WindowManager.waitUntilShown(arriving, timeout: 0.08)
                written.floating += WindowManager.write(hide, monitors: monitors).floating
                if moves.isEmpty { focus() }
                let glide = Animator.run(moves, duration: duration, gen: gen, generation: anims, store: store, monitors: monitors)
                written.floating += glide.floating
                written.oversized += glide.oversized
                written.recheck += glide.recheck
                if !written.recheck.isEmpty {
                    let again = written.recheck
                    queue.asyncAfter(deadline: .now() + 0.15) {
                        guard anims.value == gen else { return }  // a newer layout owns these windows now
                        WindowManager.recheck(again)
                    }
                }
                if let askedAt {  // a key or CLI command: how long until windows started moving
                    let first = !show.isEmpty ? shownAt : (glide.firstFrameAt ?? CACurrentMediaTime())
                    stats.latency((first - askedAt) * 1000)
                }
                if !moves.isEmpty { stats.animation(frames: glide.frames, seconds: glide.seconds, slowest: glide.slowest) }
                if debug, !moves.isEmpty {
                    log(String(format: "animated %d windows: queue %.1f ms, setup %.1f ms, %d frames, slowest %.1f ms",
                               moves.count, waited * 1000, glide.setup * 1000, glide.frames, glide.slowest * 1000))
                }
                DispatchQueue.main.async {
                    self?.afterWrite(written)
                    if !moving.isEmpty { self?.animationEnded(gen, moving) }
                }
            }
        }

        let m = model.focusedMonitor
        if warp, model.config.mouseWarping, let last = lastFocusedMonitor, last != m.id,
           let cursor = CGEvent(source: nil)?.location, !m.frame.contains(cursor) {
            let r = model.focusedWindow.map { $0.isFloating ? ($0.floatingFrame ?? $0.rect) : $0.rect } ?? m.visibleFrame
            CGWarpMouseCursorPosition(CGPoint(x: r.midX, y: r.midY))
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        lastFocusedMonitor = m.id
        updateBorder()
        updateStatus()
    }

    /// The monitors whose workspace just changed, and which way their windows slide. Always records what
    /// each monitor shows, so the next switch knows where it came from.
    private func workspaceSlides(animated: Bool) -> [MonitorID: Motion.Slide] {
        var out: [MonitorID: Motion.Slide] = [:]
        let order = model.sortedWorkspaces.map(\.name)
        for ws in model.sortedWorkspaces where model.isVisible(ws) {
            let mid = ws.monitorID
            defer { shownOn[mid] = ws.name }
            guard animated, let before = shownOn[mid], before != ws.name, let mon = model.monitor(mid),
                  let slide = Motion.slide(on: mon, among: model.monitors,
                                           forward: Motion.isForward(from: before, to: ws.name, order: order)) else { continue }
            out[mid] = slide
        }
        return out
    }

    // MARK: Trackpad gestures

    /// Starts, restarts or stops listening to the trackpad to match the config.
    private func updateTrackpad(restart: Bool = false) {
        let c = model.config
        if !c.gestures || restart || trackpad?.fingers != c.gestureFingers {
            if swipe != nil { swipeEnded(velocity: 0) }  // its end event will never come now
            trackpad?.stop()
            trackpad = nil
        }
        guard c.gestures, trackpad == nil else { return }
        let t = Trackpad(fingers: c.gestureFingers) { [weak self] e in self?.trackpadEvent(e) }
        if t.start() {
            trackpad = t
            log("gestures: \(c.gestureFingers)-finger swipes on")
        } else {
            log("gestures: no trackpad found")
        }
    }

    /// On the touch thread. The live offset goes straight to the follow loop; the rest hops to main.
    private func trackpadEvent(_ e: SwipeRecognizer.Event) {
        switch e {
        case .horizontalBegan:
            swipeTrack.reset()
            DispatchQueue.main.async { self.swipeBegan() }
        case .horizontal(let travel):
            swipeTrack.move(travel)
        case .horizontalEnded(let travel, let velocity):
            swipeTrack.move(travel)
            DispatchQueue.main.async { self.swipeEnded(velocity: velocity) }
        case .up: DispatchQueue.main.async { self.zoomGesture(true) }
        case .down: DispatchQueue.main.async { self.zoomGesture(false) }
        }
    }

    /// Sideways swipe: the current workspace and its neighbours move with the fingers, like Spaces. With no
    /// room beside the display (another display there) or animations off, it just switches on lift.
    private func swipeBegan() {
        guard swipe == nil, modDrag == nil, !tap.isMouseDown, let mon = model.monitor(model.focusedWorkspace.monitorID) else { return }
        let ws: Workspace = model.focusedWorkspace
        let (prev, next) = (model.adjacentWorkspace(forward: false), model.adjacentWorkspace(forward: true))
        let width = Double(mon.frame.width)
        let gain = 1.8 * width  // about half the trackpad's width is a whole screen
        let (hasPrev, hasNext) = (prev != nil, next != nil)
        swipeTrack.setMap { travel in
            let x = travel * gain
            // Fingers right bring the previous workspace in, left the next; with nothing there, it resists.
            if (x > 0 && !hasPrev) || (x < 0 && !hasNext) { return Motion.rubberBand(x, dimension: width) }
            return max(-width, min(width, x))
        }
        let live = model.config.animations && model.config.animationDuration > 0
            && Motion.slide(on: mon, among: model.monitors, forward: true)?.enter.dy == 0
        var homes: [WindowID: CGRect] = [:]
        var followers: [Animator.Follower] = []
        if live {
            for w in ws.allWindows where !w.isPinned {  // a pinned window stays put while the workspaces slide
                guard let el = elements[w.id], let pid = pids[w.id],
                      let base = w.isFloating ? w.floatingFrame : (lastApplied[w.id] ?? w.rect) else { continue }
                followers.append(.init(id: w.id, el: el, pid: pid, base: base, resize: false))
            }
            for (side, other) in [(-width, prev), (width, next)] {
                guard let other else { continue }
                for (id, r) in model.frames(of: other, on: mon) {
                    guard let el = elements[id], let pid = pids[id] else { continue }
                    let base = r.offsetBy(dx: side, dy: 0)
                    homes[id] = base
                    followers.append(.init(id: id, el: el, pid: pid, base: base, resize: appliedSize[id] != r.size))
                }
            }
        }
        swipe = (mon, prev, next, homes)
        border.hide()
        guard !followers.isEmpty else { return }
        animating.formUnion(followers.map(\.id))
        let gen = animGeneration.increment()
        let (track, anims, store) = (swipeTrack, animGeneration, liveFrames)
        axQueue.async { Animator.follow(followers, track: track, gen: gen, generation: anims, store: store) }
    }

    /// Fingers lifted: switch if the swipe went far or fast enough, else spring back. Either way, every window
    /// carries on from where the fingers left it, at their speed.
    private func swipeEnded(velocity: Double) {
        guard let s = swipe else { return }
        swipe = nil
        let offset = swipeTrack.state.offset
        swipeTrack.finish()
        let width = Double(s.monitor.frame.width)
        let speed = velocity * 1.8  // screens per second, + = fingers moving right
        let target = offset < 0 ? s.next : (offset > 0 ? s.prev : nil)
        let toward = offset < 0 ? -speed : speed
        if let target, Motion.commits(progress: abs(offset) / width, velocity: toward) {
            model.run("workspace \"\(target.name.replacingOccurrences(of: "\"", with: "\\\""))\"")
        }
        swipeHomes = s.homes
        swipeJustEnded = true
        apply()
    }

    /// Swipe up: zoom the focused window to the full screen; down: put it back.
    private func zoomGesture(_ up: Bool) {
        guard swipe == nil, let w = model.focusedWindow, !w.isFloating else { return }
        guard up != (w.workspace?.fullscreen === w) else { return }
        model.run("zoom toggle", on: w.id)
        scheduleApply()
    }

    /// The animation landed. Its windows' late move notifications are still ours for a moment.
    private func animationEnded(_ gen: Int, _ ids: [WindowID]) {
        guard gen == animGeneration.value else { return }  // a newer layout took these windows over
        animating.removeAll()
        let until = Date().addingTimeInterval(0.3)
        for id in ids { settling[id] = until }
        refreshCursor()
    }

    /// A window that moves under a still cursor never hears that the cursor is now over it, so it keeps a stale
    /// cursor: a game that hid it for play doesn't show it again in its menu (it got focus while still sliding
    /// in), a text view keeps an arrow, and so on. A zero-distance move of the real cursor makes the app under
    /// it update. Tagged, so focus-follows-mouse ignores it.
    private func refreshCursor() {
        guard let p = CGEvent(source: nil)?.location,
              let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
        e.setIntegerValueField(.eventSourceUserData, value: EventTap.cursorRefreshTag)
        e.post(tap: .cghidEventTap)
    }

    private struct Written {
        /// Floating windows' frames, read just before hiding them.
        var floating: [(WindowID, CGRect)] = []
        /// Windows that came out bigger than their tile: the app won't go smaller.
        var oversized: [(id: WindowID, actual: CGSize, wanted: CGSize)] = []
        /// Given a whole new frame (new, shown again at another size, or crossing displays): see `recheck`.
        var recheck: [(el: AXUIElement, frame: CGRect)] = []
    }

    private func afterWrite(_ w: Written) {
        for (id, f) in w.floating where onScreen(f) { model.syncFloatingFrame(id, f) }
        guard !w.oversized.isEmpty else { return }
        // Look again shortly: an app that is merely slow to resize must not be mistaken for one with a minimum.
        let checks = w.oversized.compactMap { o in elements[o.id].map { (o, $0) } }
        eventQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            let still = checks.compactMap { o, el in el.size.map { (o.id, $0, o.wanted) } }
            DispatchQueue.main.async {
                guard let self else { return }
                var relayout = false
                for (id, actual, wanted) in still where self.lastApplied[id]?.size == wanted
                    && self.model.noteMinimumSize(id, actual: actual, wanted: wanted) {
                    if self.debug { log("window \(id) won't go below \(actual) (asked \(wanted)); tiling around it") }
                    relayout = true
                }
                if relayout { self.scheduleApply() }
            }
        }
    }

    /// Runs on `axQueue`. One thread per app.
    private static func write(_ groups: [pid_t: [Job]], monitors: [Monitor]) -> Written {
        guard !groups.isEmpty else { return Written() }
        let list = Array(groups)
        let lock = NSLock()
        var out = Written()
        DispatchQueue.concurrentPerform(iterations: list.count) { i in
            let (pid, jobs) = list[i]
            let app = AXUIElement.app(pid)
            // Some apps animate frame changes while this is on (set by e.g. VoiceOver/Magnet).
            let enhanced = app.bool("AXEnhancedUserInterface") == true
            if enhanced { app.set("AXEnhancedUserInterface", false) }
            var local = Written()
            AXUIElementSetMessagingTimeout(app, 0.25)
            for job in jobs {
                // A hung app costs a quarter second, not the 1 s default per call (×4 per window).
                AXUIElementSetMessagingTimeout(job.el, 0.25)
                defer { AXUIElementSetMessagingTimeout(job.el, 0) }
                switch job.action {
                case .frame(let r, let positionOnly, let from):
                    if positionOnly {
                        job.el.setPosition(r.origin)
                        continue
                    }
                    if let f = from, sameMonitor(f, r, monitors) {
                        // Growing: move first, then grow into place. Shrinking: shrink first, then move.
                        // Either way the window never pokes past its final edges mid-change.
                        if r.width > f.width || r.height > f.height {
                            job.el.setPosition(r.origin)
                            job.el.setSize(r.size)
                        } else {
                            job.el.setSize(r.size)
                            job.el.setPosition(r.origin)
                        }
                    } else {
                        job.el.setFrame(r)  // new or crossing monitors: size → position → size
                        local.recheck.append((job.el, r))
                    }
                    // Asked to get smaller: an app with a minimum size stops short and overlaps its neighbour.
                    // One read to find out, so the layout can make room.
                    if from.map({ r.width < $0.width - 0.5 || r.height < $0.height - 0.5 }) ?? true, let s = job.el.size,
                       s.width > r.width + 2 || s.height > r.height + 2 {
                        local.oversized.append((job.id, s, r.size))
                    }
                case .center(let v):
                    if let s = job.el.size {
                        job.el.setPosition(CGPoint(x: v.midX - s.width / 2, y: v.midY - s.height / 2))
                    }
                case .hide(let mid, let knownWidth, let readFrame):
                    if readFrame, let f = job.el.frame { local.floating.append((job.id, f)) }
                    job.el.setPosition(hidePoint(mid, monitors: monitors) {
                        let live = job.el.size
                        return CGSize(width: knownWidth ?? live?.width ?? 0, height: live?.height ?? 0)
                    })
                }
            }
            if enhanced { app.set("AXEnhancedUserInterface", true) }
            if !local.floating.isEmpty || !local.oversized.isEmpty || !local.recheck.isEmpty {
                lock.withLock {
                    out.floating += local.floating
                    out.oversized += local.oversized
                    out.recheck += local.recheck
                }
            }
        }
        return out
    }

    /// A window moved to another display takes a moment to learn which display it's on, and until then sizes
    /// itself against the old one: the last resize of a size → position → size write can land clipped to the old
    /// display's edge. Look once more and put it right. Runs on `axQueue`.
    private static func recheck(_ list: [(el: AXUIElement, frame: CGRect)]) {
        for (el, r) in list {
            AXUIElementSetMessagingTimeout(el, 0.25)
            defer { AXUIElementSetMessagingTimeout(el, 0) }
            guard let f = el.frame else { continue }
            if abs(f.minX - r.minX) > 2 || abs(f.minY - r.minY) > 2 || abs(f.width - r.width) > 2 || abs(f.height - r.height) > 2 {
                el.setFrame(r)
            }
        }
    }

    /// Polls the window server (cheap, no app round trip) until every window is at its target origin.
    private static func waitUntilShown(_ targets: [WindowID: CGPoint], timeout: TimeInterval) {
        guard !targets.isEmpty else { return }
        var ptrs = targets.keys.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let ids = CFArrayCreate(nil, &ptrs, ptrs.count, nil) else { return }
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            guard let list = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return }
            let arrived = list.filter { d in
                guard let n = d[kCGWindowNumber as String] as? Int, let target = targets[WindowID(n)],
                      let b = d[kCGWindowBounds as String] as? [String: CGFloat], let x = b["X"], let y = b["Y"] else { return false }
                return abs(x - target.x) < 2 && abs(y - target.y) < 2
            }
            if arrived.count >= targets.count { return }
            usleep(2_000)
        } while Date() < deadline
    }

    private func updateBorder() {
        let c = model.config
        guard c.borderWidth > 0, let f = model.focusedWindow, model.focusedWorkspace.fullscreen !== f,
              !tap.isMouseDown, modDrag == nil, !spaces.activeIsFullscreen, Date() >= fullscreenGuardUntil,
              let el = elements[f.id] else { return border.hide() }
        let (id, width, radius, color) = (f.id, c.borderWidth, c.borderRadius, c.borderColor)
        axQueue.async { [weak self] in  // after the queued moves, so we read the final frame
            let frame = el.frame
            DispatchQueue.main.async {
                guard let self, let frame, self.model.focusedWindow?.id == id, !self.spaces.activeIsFullscreen else { return }
                self.border.show(around: frame, above: id, width: width, radius: radius, color: color)
            }
        }
    }

    func updateStatus() {
        statusBar.update(model: model, secureInput: secureInput, spacesWarning: spacesWarning)
    }

    // MARK: macOS Spaces

    private var spaces = Spaces.Summary()
    private var warnedAboutDesktops = false

    /// Why tiling can't see some windows right now, or nil.
    var spacesWarning: String? {
        var parts: [String] = []
        if spaces.extraDesktops > 0 {
            parts.append("You have \(spaces.extraDesktops + 1) macOS desktops. Windows on the other desktops can't be tiled. "
                         + "Close the extra ones in Mission Control: panespace workspaces (Caps+1…9) replace them.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    private func checkSpaces() {
        let s = Spaces.summary()
        if spaces.activeIsFullscreen, !s.activeIsFullscreen {
            // Back on the desktop from a full-screen Space: re-scan, and fix anything that drifted meanwhile.
            lastApplied.removeAll()
            appliedSize.removeAll()
            requestSync(.all)
            scheduleApply()
        }
        defer {
            if s != spaces {
                let wasFullscreen = spaces.activeIsFullscreen
                spaces = s
                updateStatus()
                if wasFullscreen != s.activeIsFullscreen { updateBorder() }
            }
        }
        // A window went into macOS full screen. Apps do that for videos and games, and that's theirs to keep:
        // set the window aside like a minimized one (the rest re-tile), and it comes back when it leaves.
        // Only a click on the green button just before becomes Panespace's zoom instead, so it stays tiled.
        let now = Set(s.fullscreenWindows.map(\.window))
        if now != nativeFullscreen {
            let left = nativeFullscreen.subtracting(now)
            nativeFullscreen = now
            if !left.isEmpty {
                // Out of full screen: back in its tile, and with the keyboard, as macOS gives it (a neighbour
                // would otherwise take it, since the model moved on while it was away).
                if let id = left.first(where: { fullscreenAway[$0] != nil && parked[$0] != nil }) {
                    focusWhenBack = (id, Date().addingTimeInterval(3))
                }
                requestSync(.all)  // back on the desktop: into the layout right away
                // The first look can land mid-animation (still full screen, or still covering the display), and
                // nothing announces the end of it: look again a few times, like after an app launch.
                let apps = Set(left.compactMap { fullscreenAway[$0]?.pid })
                if !apps.isEmpty {
                    for d in [0.5, 1.0, 2.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.requestSync(.apps(apps)) }
                    }
                }
            }
        }
        for fs in s.fullscreenWindows where !pullingBack.contains(fs.window) {
            if model.config.interceptNativeFullscreen, let g = greenButton, g.id == fs.window, Date().timeIntervalSince(g.at) < 3 {
                greenButton = nil
                pullBack(fs)
            } else if model.windows[fs.window] != nil {
                enteredFullscreen(fs.window, pid: fs.pid)
                scheduleApply()
            }
        }
        if s.extraDesktops > 0, !warnedAboutDesktops {
            warnedAboutDesktops = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.showDesktopsAlert() }
        }
    }

    /// A tiled (or floating) window went into macOS full screen: it leaves the layout until it comes back.
    private func enteredFullscreen(_ id: WindowID, pid: pid_t) {
        guardFullscreenTransition()
        if let w = model.windows[id], let el = elements[id] { fullscreenAway[id] = (w.info, el, pid) }
        park(id)
        forget(id)
    }

    private var pullingBack = Set<CGWindowID>()
    /// Windows that left macOS full screen and get panespace fullscreen as soon as they're back in the layout.
    private var fullscreenOnReturn = Set<CGWindowID>()

    private func pullBack(_ fs: Spaces.FullscreenWindow) {
        pullingBack.insert(fs.window)
        let cached = elements[fs.window]
        eventQueue.async { [weak self] in
            // A window on another Space usually isn't listed; the cached element or the app's own list may still work.
            func find() -> AXUIElement? {
                cached ?? AXUIElement.app(fs.pid).windowsIfAvailable?.first { $0.windowID == fs.window }
            }
            var el = find()
            if el == nil {
                // Not reachable from here: let macOS switch to it, then ask the app for its focused window.
                DispatchQueue.main.sync { _ = NSRunningApplication(processIdentifier: fs.pid)?.activate() }
                Thread.sleep(forTimeInterval: 0.8)
                el = AXUIElement.app(fs.pid).focusedWindow.flatMap { $0.windowID == fs.window ? $0 : nil } ?? find()
            }
            el?.set("AXFullScreen", false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {  // macOS's exit animation
                guard let self else { return }
                self.pullingBack.remove(fs.window)
                guard el != nil else { return log("couldn't bring window \(fs.window) out of macOS full screen") }
                self.fullscreenOnReturn.insert(fs.window)
                self.lastApplied[fs.window] = nil
                self.appliedSize[fs.window] = nil
                self.requestSync(.all)
            }
        }
    }

    private var alertPanel: AlertPanel?

    /// Not modal: a modal alert would block the main thread, and with it every shortcut.
    func showDesktopsAlert() {
        guard let text = spacesWarning, alertPanel == nil else { return }
        alertPanel = AlertPanel(
            title: "panespace works best with one desktop",
            text: text + "\n\nIn Mission Control, hover the row at the top and click × on the extra desktops. "
                + "Their windows move to the desktop you keep.",
            buttons: [
                ("Open Mission Control", {
                    Process.launchedProcess(launchPath: "/System/Applications/Mission Control.app/Contents/MacOS/Mission Control",
                                            arguments: [])
                }),
                ("Later", {}),
            ],
            onClose: { [weak self] in self?.alertPanel = nil })
    }
}

/// Two frames of the same native tab group (equal up to rounding).
func sameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
}

/// Where to park a window so ~1px stays on its monitor (macOS refuses fully off-screen frames).
/// The sliver goes on the screen's own edge, not the visible frame's, so a visible Dock covers it. Of the bottom
/// corners and, failing those, the side edges, picks the spot where the window spills least onto other displays
/// (3+ displays, or one below), then the one leaving the least of it on screen. `size` is read only when the
/// bottom-right corner has another display beside or below it.
func hidePoint(_ id: MonitorID, monitors: [Monitor], size: () -> CGSize) -> CGPoint {
    guard let m = monitors.first(where: { $0.id == id }) ?? monitors.first else { return .zero }
    let f = m.frame, top = m.visibleFrame.minY  // never above the menu bar: macOS pushes title bars below it
    let others = monitors.filter { $0.id != m.id }.map(\.frame)
    let bottomRight = CGPoint(x: f.maxX - 1, y: f.maxY - 1)
    // Nothing to the right of or below this screen: the corner is free whatever the window's size.
    let quadrant = CGRect(x: bottomRight.x, y: bottomRight.y, width: .greatestFiniteMagnitude / 4, height: .greatestFiniteMagnitude / 4)
    let rightBand = CGRect(x: f.maxX, y: f.minY - 1, width: .greatestFiniteMagnitude / 4, height: f.height + 2)
    if !others.contains(where: { $0.intersects(quadrant) || $0.intersects(rightBand) }) { return bottomRight }
    let s = size()
    func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
    let spots = [
        bottomRight,
        CGPoint(x: f.minX + 1 - s.width, y: f.maxY - 1),
        CGPoint(x: f.maxX - 1, y: top),
        CGPoint(x: f.minX + 1 - s.width, y: top),
    ]
    func score(_ p: CGPoint) -> (CGFloat, CGFloat) {
        let r = CGRect(origin: p, size: s)
        return (others.reduce(0) { $0 + area($1.intersection(r)) }, area(f.intersection(r)))
    }
    return spots.min { score($0) < score($1) } ?? bottomRight
}

/// An NSAlert shown as a floating window instead of modally, so panespace keeps responding while it's up.
final class AlertPanel: NSObject {
    private let alert = NSAlert()
    private var actions: [() -> Void] = []
    private let onClose: () -> Void

    init(title: String, text: String, buttons: [(String, () -> Void)], onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
        alert.messageText = title
        alert.informativeText = text
        for (i, (label, action)) in buttons.enumerated() {
            let b = alert.addButton(withTitle: label)
            b.tag = i
            b.target = self
            b.action = #selector(pressed(_:))
            actions.append(action)
        }
        alert.layout()
        alert.window.level = .floating
        alert.window.center()
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
    }

    @objc private func pressed(_ sender: NSButton) {
        alert.window.orderOut(nil)
        actions[sender.tag]()
        onClose()
    }
}

