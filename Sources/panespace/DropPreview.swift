import AppKit
import PanespaceCore
import QuartzCore

/// The area shown while a tiled window is dragged: where it lands if let go now, and what happens there (a badge:
/// swap, a side, or a whole display). Frosted like macOS's own tiling preview, tinted with the accent color.
/// Click-through, above other windows, glides from one target to the next and fades in and out.
final class DropPreview {
    enum Kind: Equatable {
        case swap, side(Direction), workspace
        /// Where a window being resized will settle (a neighbour won't shrink further): no badge.
        case settle
    }

    private let window: NSWindow
    private let tint = CALayer()
    private let badge = NSVisualEffectView()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var target: CGRect?
    private var kind: Kind?

    init() {
        window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]  // never over a full-screen video
        window.alphaValue = 0

        let frost = NSVisualEffectView()
        frost.material = .hudWindow
        frost.blendingMode = .behindWindow
        frost.state = .active
        frost.wantsLayer = true
        frost.layer?.cornerCurve = .continuous
        frost.layer?.masksToBounds = true
        frost.layer?.borderWidth = 2
        frost.layer?.addSublayer(tint)
        window.contentView = frost

        badge.material = .hudWindow
        badge.blendingMode = .withinWindow
        badge.state = .active
        badge.wantsLayer = true
        badge.layer?.cornerCurve = .continuous
        badge.layer?.cornerRadius = 15
        badge.layer?.masksToBounds = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        icon.contentTintColor = .white
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        let row = NSStackView(views: [icon, label])
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 14)
        row.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: badge.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: badge.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])
        frost.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.centerXAnchor.constraint(equalTo: frost.centerXAnchor),
            badge.centerYAnchor.constraint(equalTo: frost.centerYAnchor),
            badge.heightAnchor.constraint(equalToConstant: 30),
        ])
    }

    /// `r` in Accessibility coordinates (top-left origin); nil hides it. `radius` matches the tiles' corners.
    func show(_ r: CGRect?, kind: Kind = .settle, radius: CGFloat = 12) {
        guard let r else { return hide() }
        guard r != target || kind != self.kind else { return }
        let wasShown = target != nil
        target = r
        let h = NSScreen.screens.first?.frame.height ?? 0
        let f = NSRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height).insetBy(dx: 6, dy: 6)
        style(radius: radius)
        if kind != self.kind { setBadge(kind) }
        self.kind = kind
        if wasShown {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.16
                c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)  // quick out, soft landing
                c.allowsImplicitAnimation = true
                window.animator().setFrame(f, display: true)
                window.animator().alphaValue = 1
            }
        } else {
            window.setFrame(f, display: true)
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.12
                window.animator().alphaValue = 1
            }
        }
        // The badge hides when the area is too small to hold it.
        badge.isHidden = kind == .settle || f.width < badge.fittingSize.width + 24 || f.height < 60
    }

    func hide() {
        guard target != nil else { return }
        target = nil
        kind = nil
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.1
            window.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.target == nil else { return }  // shown again meanwhile
            self.window.orderOut(nil)
        })
    }

    /// Follows the accent color and light/dark mode the user picked.
    private func style(radius: CGFloat) {
        guard let layer = window.contentView?.layer else { return }
        let accent = NSColor.controlAccentColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.cornerRadius = max(radius - 2, 6)
        layer.borderColor = accent.withAlphaComponent(0.9).cgColor
        tint.frame = layer.bounds
        tint.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        tint.backgroundColor = accent.withAlphaComponent(0.22).cgColor
        badge.layer?.backgroundColor = accent.withAlphaComponent(0.85).cgColor
        CATransaction.commit()
    }

    private func setBadge(_ kind: Kind) {
        let (symbol, text): (String, String)
        switch kind {
        case .swap: (symbol, text) = ("arrow.left.arrow.right", "Swap")
        case .side(.left): (symbol, text) = ("rectangle.lefthalf.inset.filled", "Left")
        case .side(.right): (symbol, text) = ("rectangle.righthalf.inset.filled", "Right")
        case .side(.up): (symbol, text) = ("rectangle.tophalf.inset.filled", "Top")
        case .side(.down): (symbol, text) = ("rectangle.bottomhalf.inset.filled", "Bottom")
        case .workspace: (symbol, text) = ("macwindow", "Move here")
        case .settle: return
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)
        label.stringValue = text
    }
}

extension DropTarget {
    var previewKind: DropPreview.Kind {
        switch zone {
        case .swap: return .swap
        case .beside(_, let d): return .side(d)
        case .workspace: return .workspace
        }
    }
}
