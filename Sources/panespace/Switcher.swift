import AppKit
import PanespaceCore

/// The window switcher (leader + Space or K): a search box over every window, command-palette style.
/// Type to filter (fuzzy, app names count most), ↑/↓ or ⌃N/⌃P to pick, Return to jump there, Esc to leave.
final class SwitcherPanel: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private var panel: KeyPanel?
    private var scrim: NSWindow?
    private let field = NSTextField()
    private let table = NSTableView()
    private let section = NSTextField(labelWithString: "")
    private let empty = NSTextField(labelWithString: "No windows match")
    private let preview = WindowPreview()
    private var previewing = false
    private var lastQuery = ""
    private let scroll = NSScrollView()
    private var scrollHeight: NSLayoutConstraint?
    private var index = Fuzzy.Index([])
    private var shown: [SwitcherEntry] = []
    /// App icons, drawn once at row size off the main thread: a full .icns decoded while drawing a row costs
    /// tens of milliseconds the first time.
    private var icons: [String: NSImage] = [:]
    private var iconsPending = Set<String>()
    private static let iconQueue = DispatchQueue(label: "panespace.switcher.icons", qos: .userInitiated)
    private var onPick: ((WindowID?) -> Void)?
    /// What the panel is doing, for the stall watchdog.
    var note: ((String) -> Void)?
    private var screenFrame = NSRect.zero
    private var anchorTop: CGFloat = 0
    var isOpen: Bool { (panel?.isVisible ?? false) && !closing }
    /// Hidden (transparent) but still ordered in until it stops being the key window: see `close`.
    private var closing = false
    private var closeGeneration = 0

    private static let width: CGFloat = 650
    private static let rowHeight: CGFloat = 48
    private static let maxRows = 8
    private static let headerHeight: CGFloat = 62
    private static let sectionHeight: CGFloat = 24
    private static let listBottom: CGFloat = 8
    private static let footerHeight: CGFloat = 46
    private static let radius: CGFloat = 22

    /// Construct the first page after startup, without ordering a window or taking focus.
    func prepare(_ entries: [SwitcherEntry], on frame: NSRect) {
        guard panel == nil else { return }
        screenFrame = frame
        anchorTop = frame.minY + frame.height * 0.72
        panel = build()
        index.update(entries)
        prefetchIcons(entries)
        reload()
        panel?.contentView?.layoutSubtreeIfNeeded()
        for row in 0..<min(shown.count, Self.maxRows) {
            _ = table.view(atColumn: 0, row: row, makeIfNecessary: true)
        }
    }

    /// Opens on `screenFrame` (Cocoa coordinates). `pick` gets the chosen window, or nil when dismissed.
    func show(_ entries: [SwitcherEntry], on screenFrame: NSRect, pick: @escaping (WindowID?) -> Void) {
        if isOpen { return close(nil) }  // the same key again closes it
        note?("switcher: open")
        index.update(entries)
        prefetchIcons(entries)
        onPick = pick
        self.screenFrame = screenFrame
        anchorTop = screenFrame.minY + screenFrame.height * 0.72
        let p = panel ?? build()
        panel = p
        field.stringValue = ""
        reload(preserveSelection: false)
        showScrim(on: screenFrame)
        NSApp.activate(ignoringOtherApps: true)
        closing = false
        closeGeneration &+= 1
        p.ignoresMouseEvents = false
        p.alphaValue = 1
        p.makeKeyAndOrderFront(nil)
        p.makeFirstResponder(field)
    }

    /// A soft dim over the whole display behind the panel, so the palette reads as the one thing in front.
    /// Click-through: a click anywhere still lands in the app under it, which dismisses the switcher.
    private func showScrim(on visible: NSRect) {
        let full = NSScreen.screens.first { $0.visibleFrame == visible }?.frame ?? visible
        let w = scrim ?? {
            let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
            w.isOpaque = false
            w.hasShadow = false
            w.ignoresMouseEvents = true
            w.isReleasedWhenClosed = false
            w.backgroundColor = NSColor.black.withAlphaComponent(0.17)
            w.level = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue - 1)
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
            scrim = w
            return w
        }()
        w.setFrame(full, display: false)
        w.alphaValue = 1
        w.orderFrontRegardless()
    }

    private func build() -> KeyPanel {
        let p = KeyPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                         backing: .buffered, defer: false)
        p.level = .modalPanel
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.delegate = self
        p.onKey = { [weak self] e in self?.key(e) ?? false }

        let bg = PanelBackground(radius: Self.radius)
        p.contentView = bg
        let tint = Tint()
        let rim = Rim(radius: Self.radius)

        let glass = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)!)
        glass.symbolConfiguration = .init(pointSize: 17, weight: .regular)
        glass.contentTintColor = .secondaryLabelColor
        field.placeholderAttributedString = NSAttributedString(string: "Search apps, windows or workspaces…", attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        field.font = .systemFont(ofSize: 17, weight: .regular)
        field.textColor = .labelColor
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.setAccessibilityLabel("Search windows")
        field.delegate = self
        field.cell?.isScrollable = true
        // Never a password or one-time-code field. Untyped, AppKit's AutoFill heuristics inspect it every time the
        // switcher opens and build a one-time-code popup window for it, each time.
        field.contentType = NSTextContentType(rawValue: "app.panespace.search")

        section.font = .systemFont(ofSize: 12, weight: .medium)
        section.textColor = .secondaryLabelColor

        let col = NSTableColumn(identifier: .init("w"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = false
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clickedRow)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13.5)
        empty.alignment = .center

        let line = Hairline()
        let footer = Self.footer()
        preview.isHidden = true
        preview.onRequestAccess = { [weak self] in self?.close(nil) }
        section.lineBreakMode = .byTruncatingTail

        for v in [tint, glass, field, section, scroll, preview, empty, line, footer, rim] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            bg.addSubview(v)
        }
        let h = Self.headerHeight
        scrollHeight = scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight)
        NSLayoutConstraint.activate([
            tint.topAnchor.constraint(equalTo: bg.topAnchor),
            tint.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
            tint.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            rim.topAnchor.constraint(equalTo: bg.topAnchor),
            rim.bottomAnchor.constraint(equalTo: bg.bottomAnchor),
            rim.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            rim.trailingAnchor.constraint(equalTo: bg.trailingAnchor),

            glass.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 22),
            glass.centerYAnchor.constraint(equalTo: bg.topAnchor, constant: h / 2 + 2),
            field.leadingAnchor.constraint(equalTo: glass.trailingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -22),
            field.centerYAnchor.constraint(equalTo: glass.centerYAnchor),

            section.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 22),
            section.trailingAnchor.constraint(lessThanOrEqualTo: bg.trailingAnchor, constant: -22),
            section.bottomAnchor.constraint(equalTo: bg.topAnchor, constant: h + Self.sectionHeight - 8),

            scroll.topAnchor.constraint(equalTo: bg.topAnchor, constant: h + Self.sectionHeight),
            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8),
            scrollHeight!,
            preview.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 8),
            preview.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -8),
            preview.topAnchor.constraint(equalTo: scroll.topAnchor),
            preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),

            line.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: Self.listBottom),
            line.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            line.heightAnchor.constraint(equalToConstant: 1),
            footer.topAnchor.constraint(equalTo: line.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: bg.trailingAnchor, constant: -18),
            footer.heightAnchor.constraint(equalToConstant: Self.footerHeight),
        ])
        return p
    }

    /// ↑ ↓ Navigate   Enter Select   Esc Close
    private static func footer() -> NSStackView {
        func hint(_ keys: [String], _ label: String) -> NSStackView {
            let caps = keys.map { Keycap($0) as NSView }
            let text = NSTextField(labelWithString: label)
            text.font = .systemFont(ofSize: 13, weight: .regular)
            text.textColor = .secondaryLabelColor
            let s = NSStackView(views: caps + [text])
            s.orientation = .horizontal
            s.spacing = 6
            s.setCustomSpacing(9, after: caps.last!)
            return s
        }
        let s = NSStackView(views: [hint(["Tab"], "Next"), hint(["↑", "↓"], "Navigate"), hint(["↩"], "Switch"), hint(["⌘Y"], "Preview"), hint(["Esc"], "Cancel")])
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = 16
        return s
    }

    func refresh(_ entries: [SwitcherEntry], on frame: NSRect) {
        guard isOpen else { return }
        note?("switcher: refresh")
        if frame != screenFrame {
            screenFrame = frame
            anchorTop = frame.minY + frame.height * 0.72
            showScrim(on: frame)
            layoutPanel()
        }
        if index.update(entries) {
            prefetchIcons(entries)
            reload(preserveSelection: true)
        }
    }

    private static func iconKey(_ e: SwitcherEntry) -> String { e.bundleID.isEmpty ? "pid:\(e.pid):\(e.app)" : e.bundleID }

    /// Loads and draws missing icons on a background queue; visible rows pick them up as they arrive.
    private func prefetchIcons(_ entries: [SwitcherEntry]) {
        var wanted: [(String, pid_t)] = []
        for e in entries {
            let key = Self.iconKey(e)
            if icons[key] == nil, iconsPending.insert(key).inserted { wanted.append((key, e.pid)) }
        }
        guard !wanted.isEmpty else { return }
        let scale = panel?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        Self.iconQueue.async { [weak self] in
            var drawn: [(String, NSImage?)] = []
            for (key, pid) in wanted {
                let source = NSRunningApplication(processIdentifier: pid)?.icon
                drawn.append((key, source.flatMap { Self.rasterize($0, points: 26, scale: scale) } ?? source))
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.icons.count + drawn.count > 128 { self.icons.removeAll(keepingCapacity: true) }
                for (key, img) in drawn {
                    self.iconsPending.remove(key)
                    if let img { self.icons[key] = img }
                }
                self.refreshVisibleIcons()
            }
        }
    }

    private static func rasterize(_ image: NSImage, points: CGFloat, scale: CGFloat) -> NSImage? {
        let px = Int(points * scale)
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: points, height: points)) }
    }

    private func refreshVisibleIcons() {
        guard isOpen || panel != nil else { return }
        let visible = table.rows(in: table.visibleRect)
        for row in visible.location..<(visible.location + visible.length) where shown.indices.contains(row) {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? SwitcherRow)?.setIcon(icons[Self.iconKey(shown[row])])
        }
        if previewing, shown.indices.contains(table.selectedRow) { preview.setIcon(icons[Self.iconKey(shown[table.selectedRow])]) }
    }

    private func reload(preserveSelection: Bool = false) {
        // Row frames, the scroll view and the panel would otherwise animate on every keystroke.
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        defer { NSAnimationContext.endGrouping() }
        let queryChanged = lastQuery != field.stringValue
        lastQuery = field.stringValue
        let previous = shown
        let selected = preserveSelection && previous.indices.contains(table.selectedRow) ? previous[table.selectedRow] : nil
        shown = index.filter(field.stringValue)
        // Reuse visible cells. The query also changes the highlighted characters.
        if previous.count != shown.count { table.noteNumberOfRowsChanged() }
        let visible = table.rows(in: table.visibleRect)
        var changed = IndexSet()
        for i in visible.location..<(visible.location + visible.length) where shown.indices.contains(i) {
            if queryChanged || !previous.indices.contains(i) || previous[i] != shown[i] { changed.insert(i) }
        }
        if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: [0]) }
        if shown.isEmpty { previewing = false; preview.clear(); scroll.isHidden = false }
        section.stringValue = field.stringValue.isEmpty ? "All windows" : "\(shown.count) " + (shown.count == 1 ? "match" : "matches")
        empty.stringValue = field.stringValue.isEmpty ? "No windows" : "No windows match"
        empty.isHidden = !shown.isEmpty
        layoutPanel()
        if !shown.isEmpty {
            select(selected.flatMap { old in shown.firstIndex { $0.id == old.id && $0.pid == old.pid } } ?? 0)
        }
    }

    private func layoutPanel() {
        guard let p = panel else { return }
        let chrome = Self.headerHeight + Self.sectionHeight + Self.listBottom + 1 + Self.footerHeight
        let capacity = Int((screenFrame.height - chrome - 32) / Self.rowHeight)
        let limit = max(1, min(Self.maxRows, capacity))
        let list = CGFloat(max(1, min(limit, previewing ? 6 : shown.count))) * Self.rowHeight
        scrollHeight?.constant = list
        // Reserve space for the longest list so filtering never moves the field.
        let top = max(anchorTop, screenFrame.minY + 16 + chrome + CGFloat(limit) * Self.rowHeight)
        let width = min(Self.width, screenFrame.width - 24)
        let frame = NSRect(x: screenFrame.midX - width / 2, y: top - chrome - list,
                           width: width, height: chrome + list).integral
        // Drawn with the next display cycle, together with the rows, not once here and again there.
        if p.frame != frame { p.setFrame(frame, display: false, animate: false) }
    }

    private func select(_ row: Int) {
        guard !shown.isEmpty else { return }
        let r = (row + shown.count) % shown.count
        table.selectRowIndexes([r], byExtendingSelection: false)
        table.scrollRowToVisible(r)
        scroll.isHidden = previewing
        if previewing {
            let entry = shown[r]
            section.stringValue = entry.title.isEmpty ? entry.app : entry.title
            empty.isHidden = true
            preview.display(entry, icon: icons[Self.iconKey(entry)])
        } else { preview.clear() }
    }

    /// Navigation keys, wherever the focus is in the panel. True = handled.
    private func key(_ e: NSEvent) -> Bool {
        if closing { return false }
        if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() { return false }
        note?("switcher: key \(e.keyCode)")
        if e.modifierFlags.contains(.command), e.charactersIgnoringModifiers == "y", !shown.isEmpty {
            previewing.toggle()
            if previewing { preview.refreshAccess() }
            reload(preserveSelection: true)
            return true
        }
        let ctrl = e.modifierFlags.contains(.control)
        switch (e.keyCode, ctrl, e.charactersIgnoringModifiers) {
        case (48, false, _) where e.modifierFlags.intersection([.command, .option]).isEmpty:
            select(table.selectedRow + (e.modifierFlags.contains(.shift) ? -1 : 1))
        case (125, _, _), (_, true, "n"), (_, true, "j"): select(table.selectedRow + 1)
        case (126, _, _), (_, true, "p"), (_, true, "k"): select(table.selectedRow - 1)
        case (36, _, _), (76, _, _): close(shown.indices.contains(table.selectedRow) ? shown[table.selectedRow].id : nil)
        case (53, _, _): close(nil)
        default: return false
        }
        return true
    }

    @objc private func clickedRow() {
        if shown.indices.contains(table.clickedRow) { close(shown[table.clickedRow].id) }
    }

    /// Ordering out the key window makes AppKit look for the next key window with a synchronous WindowServer
    /// query, which took 250 ms and more while the server was busy (the stall seen on Esc). So the panel turns
    /// transparent at once, focus goes back to a window, and it's ordered out once it is no longer key: then
    /// AppKit has nothing to look for.
    private func close(_ id: WindowID?) {
        guard let p = panel, p.isVisible, !closing else { return }
        note?("switcher: close")
        let pick = onPick
        onPick = nil
        preview.clear()
        previewing = false
        scroll.isHidden = false
        closing = true
        closeGeneration &+= 1
        let generation = closeGeneration
        p.alphaValue = 0
        p.ignoresMouseEvents = true
        scrim?.alphaValue = 0
        pick?(id)
        if !p.isKeyWindow { return finishClose() }
        // Nothing took the keyboard (no window to go back to): order out anyway, the slow way.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.closeGeneration == generation { self?.finishClose() }
        }
    }

    private func finishClose() {
        guard closing, let p = panel else { return }
        note?("switcher: order out")
        closing = false
        p.orderOut(nil)
        p.ignoresMouseEvents = false
        scrim?.orderOut(nil)
    }

    // Clicking elsewhere dismisses it.
    func windowDidResignKey(_ notification: Notification) {
        if closing { finishClose() } else { close(nil) }
    }

    func controlTextDidChange(_ obj: Notification) {
        note?("switcher: filter")
        reload()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SwitcherRowView() }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shown.indices.contains(row) else { return nil }  // asked after close() emptied the list
        let e = shown[row]
        let cell = (tableView.makeView(withIdentifier: .init("row"), owner: nil) as? SwitcherRow) ?? SwitcherRow()
        cell.identifier = .init("row")
        let key = Self.iconKey(e)
        let icon = icons[key]
        if icon == nil { prefetchIcons([e]) }
        let redundantApp = e.title.compare(e.app, options: .caseInsensitive) == .orderedSame
        let badge = e.isFullScreen ? "Full Screen" : e.isAway ? "Minimized" : e.workspace ?? "Scratchpad"
        cell.set(icon: icon, title: e.title.isEmpty ? e.app : e.title,
                 detail: e.title.isEmpty || redundantApp ? "" : e.app,
                 badge: badge, floating: e.isFloating, query: field.stringValue)
        return cell
    }
}

private extension NSColor {
    /// One color per appearance, resolved whenever it's drawn.
    static func adaptive(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }

    static let paletteBackground = adaptive(dark: NSColor(srgbRed: 0.17, green: 0.17, blue: 0.175, alpha: 0.96),
                                            light: NSColor(srgbRed: 0.985, green: 0.985, blue: 0.99, alpha: 0.86))
    static let paletteRim = adaptive(dark: NSColor.white.withAlphaComponent(0.10), light: NSColor.black.withAlphaComponent(0.10))
    static let paletteLine = adaptive(dark: NSColor.white.withAlphaComponent(0.07), light: NSColor.black.withAlphaComponent(0.07))
    static let paletteSelection = adaptive(dark: NSColor.white.withAlphaComponent(0.12), light: NSColor.black.withAlphaComponent(0.055))
    static let paletteChip = adaptive(dark: NSColor.white.withAlphaComponent(0.08), light: NSColor.black.withAlphaComponent(0.06))
}

/// The rounded blur behind the switcher.
private final class PanelBackground: NSVisualEffectView {
    init(radius: CGFloat) {
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Static chrome drawn by the compositor from layer properties: no backing store to fill on the CPU each time
/// the panel changes size. Colors are resolved for the current appearance in `updateLayer`.
private class LayerView: NSView {
    override var isOpaque: Bool { false }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A near-opaque neutral tint over the blur: the wallpaper's color no longer decides whether text is readable.
private final class Tint: LayerView {
    override func updateLayer() { layer?.backgroundColor = NSColor.paletteBackground.cgColor }
}

/// The hairline around the panel's edge, drawn inside its rounded corners.
private final class Rim: LayerView {
    private let radius: CGFloat
    init(radius: CGFloat) {
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func updateLayer() {
        guard let l = layer else { return }
        l.cornerRadius = radius
        l.cornerCurve = .continuous
        l.borderWidth = 1
        l.borderColor = NSColor.paletteRim.cgColor
    }
}

private final class Hairline: LayerView {
    override func updateLayer() { layer?.backgroundColor = NSColor.paletteLine.cgColor }
}

/// A rounded key: footer hints (↑, Enter, Esc) and the workspace a window lives on.
private final class Keycap: LayerView {
    private let label: NSTextField

    init(_ text: String, size: CGFloat = 12, minWidth: CGFloat = 24, height: CGFloat = 24) {
        label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: size, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: height),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    var text: String {
        get { label.stringValue }
        set { if label.stringValue != newValue { label.stringValue = newValue } }
    }

    override func updateLayer() {
        guard let l = layer else { return }
        l.cornerRadius = 6
        l.backgroundColor = NSColor.paletteChip.cgColor
    }
}

/// A borderless panel that can take the keyboard and hands navigation keys to the switcher first.
final class KeyPanel: NSPanel {
    var onKey: ((NSEvent) -> Bool)?
    override var canBecomeKey: Bool { true }
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, onKey?(e) == true { return }
        super.sendEvent(e)
    }
}

/// Inset, rounded, neutral highlight instead of the raw full-width (accent-blue) table selection.
private final class SwitcherRowView: NSTableRowView {
    // Never the emphasized (white-text) style: the highlight is light, so text keeps its own colors.
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.paletteSelection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 10, yRadius: 10).fill()
    }
}

private final class SwitcherRow: NSTableCellView {
    private let icon = NSImageView()
    private let text = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let badge = Keycap("", size: 11.5, minWidth: 26, height: 24)

    init() {
        super.init(frame: .zero)
        detail.font = .systemFont(ofSize: 12.5)
        detail.textColor = .secondaryLabelColor

        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.addArrangedSubview(title)
        text.addArrangedSubview(detail)
        text.distribution = .fill

        for v in [icon, text, badge] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        for label in [title, detail] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.usesSingleLineMode = true
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
        }
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26),
            icon.heightAnchor.constraint(equalToConstant: 26),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            text.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -14),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.35),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func setIcon(_ img: NSImage?) { if icon.image !== img { icon.image = img } }

    func set(icon img: NSImage?, title t: String, detail d: String, badge b: String, floating: Bool, query: String) {
        setIcon(img)
        title.attributedStringValue = Self.highlighted(t, query: query)
        let subtitle = d.isEmpty ? (floating ? "Floating" : "") : (floating ? d + " · Floating" : d)
        detail.stringValue = subtitle
        detail.isHidden = subtitle.isEmpty
        badge.text = b
    }

    /// The query's characters in order: the ones that matched in full white (or black), the rest a step dimmer.
    private static func highlighted(_ text: String, query: String) -> NSAttributedString {
        let size: CGFloat = 14.5
        let base: NSColor = query.isEmpty ? .labelColor : .secondaryLabelColor
        let s = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .regular), .foregroundColor: base,
        ])
        var from = text.startIndex
        for ch in query where !ch.isWhitespace {
            guard let r = text.range(of: String(ch), options: .caseInsensitive, range: from..<text.endIndex) else { break }
            let range = NSRange(r, in: text)
            s.addAttributes([.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor],
                            range: range)
            from = r.upperBound
        }
        return s
    }
}
