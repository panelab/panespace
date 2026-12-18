import CoreGraphics

public enum TabMatch {
    /// With two possible owners the frame is ambiguous. Never transfer focus or a tile arbitrarily.
    public static func uniqueSibling(of frame: CGRect, among visible: [(WindowID, CGRect)]) -> WindowID? {
        guard !frame.isEmpty else { return nil }
        var match: WindowID?
        for (id, r) in visible where abs(frame.minX - r.minX) <= 1 && abs(frame.minY - r.minY) <= 1
            && abs(frame.width - r.width) <= 1 && abs(frame.height - r.height) <= 1 {
            if match != nil { return nil }
            match = id
        }
        return match
    }

    /// Same frame as several visible windows: the one whose native tab bar lists this tab's title owns it.
    /// `tabs` is nil for a window without a tab bar. Still nil when the titles don't settle it.
    public static func owner(of frame: CGRect, title: String,
                             among visible: [(id: WindowID, frame: CGRect, tabs: [String]?)]) -> WindowID? {
        if let id = uniqueSibling(of: frame, among: visible.map { ($0.id, $0.frame) }) { return id }
        guard !frame.isEmpty, !title.isEmpty else { return nil }
        let same = visible.filter { uniqueSibling(of: frame, among: [($0.id, $0.frame)]) != nil }
        let listing = same.filter { $0.tabs?.contains(title) == true }
        return listing.count == 1 ? listing[0].id : nil
    }
}
