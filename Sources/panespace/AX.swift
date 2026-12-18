import AppKit
import PanespaceCore
import ApplicationServices
import MacKit

/// Private but stable since 10.x; maps an AX window to its CGWindowID. Exported from HIServices.
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

extension AXUIElement {
    static func app(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }

    func raw(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &v) == .success ? v : nil
    }

    func string(_ name: String) -> String? { raw(name) as? String }

    func bool(_ name: String) -> Bool? { (raw(name) as? NSNumber)?.boolValue }

    func element(_ name: String) -> AXUIElement? {
        guard let v = raw(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    var role: String? { string(kAXRoleAttribute) }
    var subrole: String? { string(kAXSubroleAttribute) }
    var title: String { string(kAXTitleAttribute) ?? "" }
    // One round trip for the state needed on every scan. Some bridges only implement single reads.
    var scanState: (minimized: Bool, fullscreen: Bool, overlay: Bool)? {
        let keys = [kAXMinimizedAttribute, "AXFullScreen", kAXSubroleAttribute, "AXIdentifier"]
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, [], &values)
        if error == .cannotComplete { return nil }
        guard error == .success, let result = values as? [Any], result.count == keys.count else {
            return (isMinimized, isFullScreen, false)
        }
        let overlay = WindowTraits.isOverlay(subrole: result[2] as? String, identifier: result[3] as? String)
        return ((result[0] as? NSNumber)?.boolValue ?? isMinimized,
                (result[1] as? NSNumber)?.boolValue ?? isFullScreen, overlay)
    }

    /// Titles in the window's native tab bar (Finder, Terminal, Ghostty...), nil without one.
    var tabTitles: [String]? {
        guard let children = raw(kAXChildrenAttribute) as? [AXUIElement],
              let group = children.first(where: { $0.role == kAXTabGroupRole }),
              let tabs = group.raw(kAXTabsAttribute) as? [AXUIElement] ?? group.raw(kAXChildrenAttribute) as? [AXUIElement]
        else { return nil }
        return tabs.map(\.title)
    }

    var isMinimized: Bool { bool(kAXMinimizedAttribute) ?? false }
    /// In macOS full screen (its own Space), or on its way there.
    var isFullScreen: Bool { bool("AXFullScreen") ?? false }
    var focusedWindow: AXUIElement? { element(kAXFocusedWindowAttribute) }

    var windows: [AXUIElement] {
        guard let v = raw(kAXWindowsAttribute), CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
        return (v as! [AnyObject]).compactMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
    }

    /// nil when the app didn't answer (busy, launching). Callers must not read that as "no windows".
    var windowsIfAvailable: [AXUIElement]? {
        var v: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(self, kAXWindowsAttribute as CFString, &v)
        if err == .noValue { return [] }
        guard err == .success, let v, CFGetTypeID(v) == CFArrayGetTypeID() else { return nil }
        return (v as! [AnyObject]).compactMap {
            CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
    }

    var windowID: CGWindowID? {
        var id: CGWindowID = 0
        return _AXUIElementGetWindow(self, &id) == .success && id != 0 ? id : nil
    }

    var position: CGPoint? {
        guard let v = raw(kAXPositionAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
    }

    var size: CGSize? {
        guard let v = raw(kAXSizeAttribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
    }

    /// Position, size and full-screen state from the same AX transaction.
    var movementState: (CGRect?, Bool) {
        let keys = [kAXPositionAttribute, kAXSizeAttribute, "AXFullScreen"]
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, [], &values) == .success,
              let result = values as? [AnyObject], result.count == 3,
              CFGetTypeID(result[0]) == AXValueGetTypeID(), CFGetTypeID(result[1]) == AXValueGetTypeID()
        else { return (frame, isFullScreen) }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(result[0] as! AXValue, .cgPoint, &point),
              AXValueGetValue(result[1] as! AXValue, .cgSize, &size) else { return (frame, isFullScreen) }
        return (CGRect(origin: point, size: size), (result[2] as? NSNumber)?.boolValue ?? isFullScreen)
    }

    var frame: CGRect? {
        guard let p = position, let s = size else { return nil }
        return CGRect(origin: p, size: s)
    }

    func setPosition(_ p: CGPoint) {
        var p = p
        if let v = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(self, kAXPositionAttribute as CFString, v) }
    }

    func setSize(_ s: CGSize) {
        var s = s
        if let v = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(self, kAXSizeAttribute as CFString, v) }
    }

    /// Size → position → size: the first size can be clamped by the monitor the window is still on.
    func setFrame(_ r: CGRect) {
        setSize(r.size)
        setPosition(r.origin)
        setSize(r.size)
    }

    func set(_ name: String, _ value: Bool) {
        AXUIElementSetAttributeValue(self, name as CFString, (value ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef)
    }

    func isSettable(_ name: String) -> Bool {
        var b = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(self, name as CFString, &b) == .success && b.boolValue
    }

    @discardableResult
    func perform(_ action: String) -> Bool { AXUIElementPerformAction(self, action as CFString) == .success }
}

/// Reads what classification needs from a window (a few AX calls), for `WindowTraits.kind`.
func traits(_ w: AXUIElement, bundleID: String, layer: Int?) -> WindowTraits {
    // Most new windows support one batch for the entire title bar. Older bridges
    // can reject the batch or omit the role, in which case use the individual reads.
    let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, "AXIdentifier",
                kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXFullScreenButtonAttribute]
    var values: CFArray?
    if AXUIElementCopyMultipleAttributeValues(w, keys as CFArray, [], &values) == .success,
       let fields = values as? [AnyObject], fields.count == keys.count,
       let role = fields[0] as? String, let subrole = fields[1] as? String {
        func button(_ i: Int) -> AXUIElement? {
            guard CFGetTypeID(fields[i]) == AXUIElementGetTypeID() else { return nil }
            return (fields[i] as! AXUIElement)
        }
        return WindowTraits(bundleID: bundleID, role: role, subrole: subrole, title: fields[2] as? String ?? "",
                            identifier: fields[3] as? String, hasCloseButton: button(4) != nil,
                            hasMinimizeButton: button(5) != nil,
                            fullScreenButtonEnabled: button(6).map { $0.bool(kAXEnabledAttribute) ?? true },
                            sizeSettable: w.isSettable(kAXSizeAttribute), layer: layer)
    }
    let role = w.role ?? ""
    // Adobe's newer apps (Premiere 2026) report their main window as an AXLayoutArea: read it like a window.
    let windowLike = role == kAXWindowRole || (role == "AXLayoutArea" && bundleID.hasPrefix("com.adobe."))
    guard windowLike, layer ?? 0 == 0 else { return WindowTraits(bundleID: bundleID, role: role, layer: layer) }
    let fs = w.element(kAXFullScreenButtonAttribute)
    return WindowTraits(bundleID: bundleID, role: role, subrole: w.subrole ?? "", title: w.title,
                        identifier: w.string("AXIdentifier"),
                        hasCloseButton: w.element(kAXCloseButtonAttribute) != nil,
                        hasMinimizeButton: w.element(kAXMinimizeButtonAttribute) != nil,
                        fullScreenButtonEnabled: fs.map { $0.bool(kAXEnabledAttribute) ?? true },
                        sizeSettable: w.isSettable(kAXSizeAttribute), layer: layer)
}

func classify(_ w: AXUIElement, bundleID: String, layer: Int?) -> WindowKind {
    traits(w, bundleID: bundleID, layer: layer).kind
}

/// Window number → layer, for every window the window server knows (also off-screen).
struct ServerWindow {
    let owner: pid_t?
    let layer: Int
    /// On the current Space. A window that's on screen but gone from its app's list is closing.
    let onscreen: Bool
}

func windowServerSnapshot() -> [CGWindowID: ServerWindow] {
    guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
        as? [NSDictionary] else { return [:] }
    var out: [CGWindowID: ServerWindow] = [:]
    out.reserveCapacity(list.count)
    for d in list {
        if let n = d[kCGWindowNumber] as? CGWindowID {
            out[n] = ServerWindow(owner: d[kCGWindowOwnerPID] as? pid_t,
                                  layer: d[kCGWindowLayer] as? Int ?? 0,
                                  onscreen: d[kCGWindowIsOnscreen] as? Bool ?? false)
        }
    }
    return out
}

/// `panespace msg -t get_windows`: every window of every app as Accessibility sees it, managed or not, with how
/// Panespace classifies it. Read inside the daemon (which has the permission), off the main thread.
func allWindowsJSON() -> String {
    let server = windowServerSnapshot()
    var rows: [[String: Any]] = []
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        let el = AXUIElement.app(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.5)
        for w in el.windows {
            guard let id = w.windowID else { continue }
            var row: [String: Any] = [
                "id": Int(id), "app": app.localizedName ?? "?", "bundle_id": app.bundleIdentifier ?? "",
                "kind": classify(w, bundleID: app.bundleIdentifier ?? "", layer: server[id]?.layer).rawValue,
                "identifier": w.string("AXIdentifier") ?? "",
                "size_settable": w.isSettable(kAXSizeAttribute),
                "fullscreen_enabled": w.element(kAXFullScreenButtonAttribute).map { $0.bool(kAXEnabledAttribute) ?? true } as Any,
                "role": w.role ?? "", "subrole": w.subrole ?? "", "title": w.title,
                "fullscreen": w.isFullScreen, "minimized": w.isMinimized,
                "buttons": [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, kAXFullScreenButtonAttribute]
                    .filter { w.element($0) != nil },
            ]
            if let f = w.frame { row["frame"] = [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)] }
            if let s = server[id] { row["layer"] = s.layer }
            rows.append(row)
        }
    }
    return IPC.json(rows)
}
