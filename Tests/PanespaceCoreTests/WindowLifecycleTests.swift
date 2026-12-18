import XCTest
@testable import PanespaceCore

final class WindowLifecycleTests: XCTestCase {
    func testAmbiguousNativeTabsDoNotStealATile() {
        let f = CGRect(x: 10, y: 40, width: 600, height: 400)
        XCTAssertEqual(TabMatch.uniqueSibling(of: f, among: [(1, f.offsetBy(dx: 1, dy: -1))]), 1)
        XCTAssertNil(TabMatch.uniqueSibling(of: f, among: [(1, f), (2, f)]))
        XCTAssertNil(TabMatch.uniqueSibling(of: .zero, among: [(3, .zero)]))
    }

    func testAmbiguousTabOwnerSettledByTabBarTitles() {
        let f = CGRect(x: 0, y: 25, width: 800, height: 600)
        // Two same-sized windows on screen (two tabbed windows stacked, or a window and a same-sized panel).
        let a: (id: WindowID, frame: CGRect, tabs: [String]?) = (1, f, ["Docs", "Downloads"])
        let b: (id: WindowID, frame: CGRect, tabs: [String]?) = (2, f, ["Projects", "Music"])
        XCTAssertEqual(TabMatch.owner(of: f, title: "Downloads", among: [a, b]), 1)
        XCTAssertEqual(TabMatch.owner(of: f, title: "Music", among: [a, b]), 2)
        // Not listed anywhere, listed twice, no title, or no tab bars: still declined.
        XCTAssertNil(TabMatch.owner(of: f, title: "Mail", among: [a, b]))
        XCTAssertNil(TabMatch.owner(of: f, title: "Docs", among: [a, (2, f, ["Docs"])]))
        XCTAssertNil(TabMatch.owner(of: f, title: "", among: [a, b]))
        XCTAssertNil(TabMatch.owner(of: f, title: "Docs", among: [(1, f, nil), (2, f, nil)]))
        // A single sibling keeps the geometry-only answer, tab bar or not.
        XCTAssertEqual(TabMatch.owner(of: f, title: "Anything", among: [(3, f, nil)]), 3)
        // A different frame never matches, whatever its tabs say.
        XCTAssertNil(TabMatch.owner(of: f, title: "Docs", among: [(4, f.insetBy(dx: 40, dy: 40), ["Docs"])]))
    }

    func testLayerZeroPictureInPictureAndRegularDialogs() {
        var w = WindowTraits(bundleID: "test", title: "Video")
        XCTAssertEqual(w.kind, .tile)
        w.identifier = "PiPWindow"
        XCTAssertEqual(w.kind, .ignore)
        w.identifier = nil
        w.subrole = "AXFloatingWindow"
        XCTAssertEqual(w.kind, .float)
        w.layer = 3
        XCTAssertEqual(w.kind, .ignore)
    }

    func testRebindPreservesVariablesOtherModesAndComments() throws {
        let source = "set $mod alt\nbindsym $mod+space switcher # Search\nmode resize {\n bindsym j focus down\n}"
        let key = try XCTUnwrap(KeyCombo.parse("alt+space"))
        XCTAssertEqual(try Config.rebind(source, mode: "default", from: key, to: "fn+tab"),
                       source.replacingOccurrences(of: "$mod+space", with: "fn+tab"))
        XCTAssertThrowsError(try Config.rebind(source, mode: "default", from: key, to: "x"))
        XCTAssertThrowsError(try Config.rebind(source + "\nbindsym fn+tab hints", mode: "default", from: key, to: "fn+tab"))
        XCTAssertThrowsError(try Config.rebind(source, mode: "default", from: key, to: "fn+left"))
    }

    func testIndexUpdatesAfterRenameCloseAndIDReuse() {
        func entry(_ id: WindowID, _ pid: pid_t, _ title: String) -> SwitcherEntry {
            SwitcherEntry(id: id, app: "App", bundleID: "", pid: pid, title: title, workspace: "1", isFloating: false)
        }
        var index = Fuzzy.Index([entry(2, 1, "Old"), entry(3, 1, "Removed")])
        let changed = [entry(2, 42, "New"), entry(4, 1, "Other")]
        XCTAssertTrue(index.update(changed))
        XCTAssertFalse(index.update(changed))
        XCTAssertTrue(index.filter("old").isEmpty)
        XCTAssertEqual(index.filter("new").first?.pid, 42)
        XCTAssertTrue(index.update(changed.reversed()))
        XCTAssertEqual(index.filter("").map(\.id), [4, 2])
    }

    func testRotationRearrangementAndRestoreAfterUnplug() {
        func monitor(_ f: CGRect) -> Monitor { Monitor(id: 1, name: "Display", frame: f, visibleFrame: f, isMain: true) }
        let a = monitor(CGRect(x: 0, y: 0, width: 1600, height: 900))
        let b = monitor(CGRect(x: -900, y: 0, width: 900, height: 1600))
        let m = Model(config: Config(), monitors: [a])
        m.addWindow(1, info: WindowInfo(app: "A"), floating: true, frame: CGRect(x: 1100, y: 60, width: 500, height: 400))
        for _ in 0..<100 {
            m.setMonitors([b])
            XCTAssertTrue(b.frame.contains(m.windows[1]!.floatingFrame!))
            m.setMonitors([a])
            XCTAssertTrue(a.frame.contains(m.windows[1]!.floatingFrame!))
        }
        m.restoreFloatingFrame(1, CGRect(x: -700, y: 100, width: 500, height: 400))
        XCTAssertTrue(a.frame.contains(m.windows[1]!.floatingFrame!))
    }
}
