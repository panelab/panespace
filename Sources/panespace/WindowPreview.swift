import AppKit
import ScreenCaptureKit
import PanespaceCore

/// ⌘Y in the switcher: a live picture of the selected window, or, without Screen Recording access, a card with
/// what Panespace knows about it and a button to ask for access. Capture access is never requested on startup
/// or while searching: only the button (or ⌘,) asks, and only Settings can grant it.
final class WindowPreview: NSView {
    private let shot = NSImageView()
    private let card = NSStackView()
    fileprivate let iconView = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let button = NSButton(title: "Allow Screen Recording…", target: nil, action: nil)
    private var task: Task<Void, Never>?
    /// Asked once per time preview is turned on: the answer only changes in System Settings.
    private(set) var allowed = false
    /// The user asked for access: the switcher closes so System Settings is in front.
    var onRequestAccess: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        shot.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageScaling = .scaleProportionallyUpOrDown
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        title.alignment = .center
        detail.font = .systemFont(ofSize: 12.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.alignment = .center
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        note.maximumNumberOfLines = 3
        button.bezelStyle = .push
        button.controlSize = .regular
        button.target = self
        button.action = #selector(requestAccess)
        button.keyEquivalent = ","
        button.keyEquivalentModifierMask = .command
        for v in [iconView, title, detail, note, button] as [NSView] { card.addArrangedSubview(v) }
        card.orientation = .vertical
        card.alignment = .centerX
        card.spacing = 6
        card.setCustomSpacing(12, after: iconView)
        card.setCustomSpacing(12, after: detail)
        card.setCustomSpacing(12, after: note)
        for v in [shot, card] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            shot.leadingAnchor.constraint(equalTo: leadingAnchor), shot.trailingAnchor.constraint(equalTo: trailingAnchor),
            shot.topAnchor.constraint(equalTo: topAnchor), shot.bottomAnchor.constraint(equalTo: bottomAnchor),
            card.centerXAnchor.constraint(equalTo: centerXAnchor), card.centerYAnchor.constraint(equalTo: centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -48),
            iconView.widthAnchor.constraint(equalToConstant: 64), iconView.heightAnchor.constraint(equalToConstant: 64),
            title.widthAnchor.constraint(lessThanOrEqualToConstant: 520),
            note.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Preview turned on: look up capture access once.
    func refreshAccess() {
        if #available(macOS 14, *) { allowed = CGPreflightScreenCaptureAccess() } else { allowed = false }
    }

    func clear() {
        task?.cancel()
        task = nil
        shot.image = nil
        isHidden = true
    }

    func display(_ entry: SwitcherEntry, icon img: NSImage?) {
        clear()
        isHidden = false
        shownPid = entry.pid
        iconView.image = Self.bigIcons[entry.pid] ?? img
        loadBigIcon(entry.pid)
        title.stringValue = entry.title.isEmpty ? entry.app : entry.title
        let state = entry.isFullScreen ? "Full Screen" : entry.isAway ? "Minimized" : entry.isFloating ? "Floating" : nil
        let place = entry.workspace.map { "Workspace \($0)" } ?? (entry.isFullScreen ? nil : "Scratchpad")
        detail.stringValue = ([entry.title.isEmpty ? nil : entry.app, place, state] as [String?]).compactMap { $0 }.joined(separator: " · ")
        guard #available(macOS 14, *) else { return showCard("Live previews need macOS 14 or later.", ask: false) }
        guard allowed else {
            return showCard("Live previews need Screen Recording access for Panespace. Nothing is recorded or saved.",
                            ask: true)
        }
        showCard("Loading preview…", ask: false)
        task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 80_000_000)  // arrowing through rows doesn't capture each one
                guard let window = try await Self.window(entry.id, pid: entry.pid), !window.frame.isEmpty else {
                    self?.showCard("This window can't be previewed. It may be on another Space or still opening.", ask: false)
                    return
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let config = SCStreamConfiguration()
                let scale = min(1200 / window.frame.width, 600 / window.frame.height, 2)
                config.width = max(1, Int(window.frame.width * scale))
                config.height = max(1, Int(window.frame.height * scale))
                config.showsCursor = false
                while !Task.isCancelled {
                    let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    try Task.checkCancellation()
                    self?.shot.image = NSImage(cgImage: frame, size: .zero)
                    self?.card.isHidden = true
                    try await Task.sleep(nanoseconds: 750_000_000)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.shot.image = nil
                // Access was turned off while open, or macOS wants Panespace restarted after it was turned on.
                self?.showCard("Preview unavailable. If you just allowed Screen Recording, quit and reopen Panespace.", ask: false)
            }
        }
    }

    /// The row icon is drawn at 26 pt; the card's is drawn at 64 pt, off the main thread, once per app.
    private static var bigIcons: [pid_t: NSImage] = [:]
    private var shownPid: pid_t = 0
    private static let iconQueue = DispatchQueue(label: "panespace.preview.icon", qos: .userInitiated)

    private func loadBigIcon(_ pid: pid_t) {
        guard Self.bigIcons[pid] == nil else { return }
        let scale = window?.backingScaleFactor ?? 2
        Self.iconQueue.async { [weak self] in
            guard let source = NSRunningApplication(processIdentifier: pid)?.icon else { return }
            let px = Int(64 * scale)
            guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            source.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
            NSGraphicsContext.restoreGraphicsState()
            guard let cg = ctx.makeImage() else { return }
            let img = NSImage(cgImage: cg, size: NSSize(width: 64, height: 64))
            DispatchQueue.main.async {
                if Self.bigIcons.count > 32 { Self.bigIcons.removeAll() }
                Self.bigIcons[pid] = img
                if self?.shownPid == pid { self?.iconView.image = img }
            }
        }
    }

    private func showCard(_ text: String, ask: Bool) {
        note.stringValue = text
        button.isHidden = !ask
        card.isHidden = false
    }

    /// One window list per short while, not one per arrow key: the list costs far more than the capture.
    @available(macOS 14, *)
    @MainActor private static var cached: (at: Date, content: SCShareableContent)?

    @available(macOS 14, *)
    @MainActor private static func window(_ id: WindowID, pid: pid_t) async throws -> SCWindow? {
        func find(_ c: SCShareableContent) -> SCWindow? {
            c.windows.first { $0.windowID == id && $0.owningApplication?.processID == pid }
        }
        if let c = cached, Date().timeIntervalSince(c.at) < 3, let w = find(c.content) { return w }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try Task.checkCancellation()
        cached = (Date(), content)
        return find(content)
    }

    /// Registers Panespace in the Screen Recording list (macOS shows its own prompt the first time) and opens the
    /// pane where the user can turn it on.
    @objc func requestAccess() {
        guard !button.isHidden, !isHidden else { return }
        if #available(macOS 14, *) { _ = CGRequestScreenCaptureAccess() }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        onRequestAccess?()
    }
}

extension WindowPreview {
    /// The row icon arrived: shown until the larger one is ready.
    func setIcon(_ img: NSImage?) { if !isHidden, Self.bigIcons[shownPid] == nil { iconView.image = img } }
}
