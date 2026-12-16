import AppKit
import SlackTodosCore

/// The buttons at the right of the window's top bar: a refresh button pinned to the top-right corner, and
/// "Update to 1.2.0" beside it while an update is available. Sized like Slack's own header buttons (28pt tall,
/// 13pt text, 12pt side padding; the refresh button square). The update button is filled a shade lighter than the
/// bar; the refresh button only on hover. Both have equal
/// top and right insets and a corner radius concentric with the window's.
///
/// The refresh button is how you reload from the window itself: its panel never takes the keyboard for a click
/// (so Slack desktop keeps it), which means ⌘R only reaches the companion while you're typing in it.
@MainActor
final class TopBarControls {
    private let button = TopBarButton()
    private let refreshButton = TopBarButton(symbol: "arrow.clockwise", label: "Reload")
    private static let gap: CGFloat = 6
    private weak var window: NSWindow?
    /// "Update to …" was clicked.
    var onUpdate: (() -> Void)? {
        get { button.onClick }
        set { button.onClick = newValue }
    }
    /// The refresh button was clicked.
    var onRefresh: (() -> Void)? {
        get { refreshButton.onClick }
        set { refreshButton.onClick = newValue }
    }

    init() {
        button.isHidden = true
        refreshButton.toolTip = "Reload (⌘R)"
    }

    /// Puts the button in the window's title bar, beside the traffic lights' own view, so it gets clicks there.
    func attach(to window: NSWindow, barHeight: CGFloat) {
        self.window = window
        guard let titlebar = window.standardWindowButton(.closeButton)?.superview else { return }
        let geometry = TopBarButtonGeometry(windowCornerRadius: Self.cornerRadius(of: window), barHeight: barHeight,
                                            buttonHeight: TopBarButton.height)
        for b in [button, refreshButton] {
            b.cornerRadius = geometry.cornerRadius
            b.inset = geometry.inset
            b.autoresizingMask = [.minXMargin, .minYMargin]   // stays pinned to the top-right corner
            titlebar.addSubview(b)
        }
        layout()
        logPlacement(refreshButton, "refresh button")
    }

    func setBarColor(_ color: NSColor) {
        button.barColor = color
        refreshButton.barColor = color
    }

    func show(_ state: Updater.State) {
        switch state {
        case let .available(offer):
            button.title = "Update to \(offer.version)"
            button.isEnabled = true
            button.isHidden = false
        case .installing:
            button.title = "Updating…"
            button.isEnabled = false
            button.isHidden = false
        default:
            button.isHidden = true
        }
        layout()
        if !button.isHidden { logPlacement(button, "update button") }
    }

    /// Refresh in the corner; the update button to its left.
    private func layout() {
        guard let titlebar = refreshButton.superview else { return }
        var right = titlebar.bounds.maxX - refreshButton.inset
        for b in [refreshButton, button] where !b.isHidden {
            let size = b.intrinsicContentSize
            b.frame = NSRect(x: right - size.width, y: titlebar.bounds.maxY - b.inset - size.height,
                             width: size.width, height: size.height)
            right = b.frame.minX - Self.gap
        }
    }

    /// The window's own corner radius: macOS's value when it shares it, otherwise its usual one for this OS.
    private static func cornerRadius(of window: NSWindow) -> CGFloat {
        let key = "_cornerRadius"
        if window.responds(to: NSSelectorFromString(key)), let value = window.value(forKey: key) as? NSNumber,
           value.doubleValue > 0, value.doubleValue < 60 {
            return CGFloat(value.doubleValue)
        }
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 ? 16 : 10
    }

    /// Where the button landed, in window coordinates, for the log (checks it sits in the top bar, on screen).
    private func logPlacement(_ button: TopBarButton, _ name: String) {
        guard let window, let content = window.contentView?.superview else {
            DebugTools.log("\(name): not in a window")
            return
        }
        let frame = button.convert(button.bounds, to: nil)
        let bounds = content.bounds
        DebugTools.log("\(name) \"\(button.title)\" top=\(Int(bounds.height - frame.maxY)) right=\(Int(bounds.width - frame.maxX)) "
                       + "w=\(Int(frame.width)) h=\(Int(frame.height)) radius=\(Int(button.cornerRadius)) "
                       + "in \(Int(bounds.width))×\(Int(bounds.height)) enabled=\(button.isEnabled)")
    }
}

/// A button drawn like Slack's small header buttons, in the top bar's color family: a text button, or a square
/// icon button when made with an SF Symbol.
@MainActor
final class TopBarButton: NSView {
    static let height: CGFloat = 28
    private static let padding: CGFloat = 12
    private static let font = NSFont.systemFont(ofSize: 13, weight: .regular)

    var onClick: (() -> Void)?
    var inset: CGFloat = 6
    var cornerRadius: CGFloat = 10 { didSet { layer?.cornerRadius = cornerRadius } }
    var barColor: NSColor = NSColor(srgbRed: 0.10, green: 0.11, blue: 0.13, alpha: 1) { didSet { restyle() } }
    var title = "" {
        didSet {
            label.stringValue = title
            setAccessibilityLabel(title)
            invalidateIntrinsicContentSize()
        }
    }
    var isEnabled = true {
        didSet {
            setAccessibilityEnabled(isEnabled)
            window?.invalidateCursorRects(for: self)
            restyle()
        }
    }

    private let label = NSTextField(labelWithString: "")
    private var icon: NSImageView?
    /// The icon's symbol, uncolored; each restyle draws it in the current color.
    private var symbolImage: NSImage?
    private var hovering = false { didSet { restyle() } }
    private var pressing = false { didSet { restyle() } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: Self.height))
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        label.font = Self.font
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5),   // Slack's 1px bottom padding
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        restyle()
    }

    /// A square icon button (e.g. refresh), labelled for VoiceOver.
    convenience init(symbol: String, label accessibilityLabel: String) {
        self.init()
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        symbolImage = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityLabel)?
            .withSymbolConfiguration(config)
        let view = OpaqueImageView()
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.centerXAnchor.constraint(equalTo: centerXAnchor),
            view.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        icon = view
        label.isHidden = true
        setAccessibilityLabel(accessibilityLabel)
        restyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        if icon != nil { return NSSize(width: Self.height, height: Self.height) }
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: Self.font]).width)
        return NSSize(width: textWidth + Self.padding * 2, height: Self.height)
    }

    /// Clicks land even though the companion's panel never activates its app.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        if isEnabled { NSCursor.pointingHand.set() }
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressing = true
    }

    override func mouseUp(with event: NSEvent) {
        guard pressing else { return }
        pressing = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick?()
        return true
    }

    /// Text buttons: a shade lighter than the bar (darker on a light bar), lighter still on hover, with an outline.
    /// Icon buttons: no fill or outline and a slightly faded icon at rest; on hover (and while pressed) the text
    /// button's resting fill and a full-strength icon.
    private func restyle() {
        let bar = barColor.usingColorSpace(.sRGB) ?? barColor
        let luminance = 0.2126 * bar.redComponent + 0.7152 * bar.greenComponent + 0.0722 * bar.blueComponent
        let dark = luminance < 0.5
        let toward: NSColor = dark ? .white : .black
        let shade = { (amount: CGFloat) in (bar.blended(withFraction: amount, of: toward) ?? bar).cgColor }
        if icon != nil {
            layer?.backgroundColor = isEnabled && (hovering || pressing) ? shade(0.11) : NSColor.clear.cgColor
            layer?.borderWidth = 0
            // White on a dark bar; on a light bar white would vanish, so it stays dark there.
            let tint: NSColor = dark ? .white : NSColor(srgbRed: 0.114, green: 0.11, blue: 0.114, alpha: 1)
            // Slightly faded at rest, full strength on hover or press.
            let alpha: CGFloat = !isEnabled ? 0.4 : (hovering || pressing) ? 1 : 0.7
            icon?.image = symbolImage.map { Self.colored($0, tint.withAlphaComponent(alpha)) }
            return
        }
        layer?.backgroundColor = shade(!isEnabled ? 0.08 : pressing ? 0.07 : hovering ? 0.16 : 0.11)
        layer?.borderWidth = 1
        layer?.borderColor = (dark ? NSColor(white: 1, alpha: 0.14) : NSColor(white: 0, alpha: 0.16)).cgColor
        let text = dark ? NSColor(srgbRed: 0.91, green: 0.91, blue: 0.91, alpha: 1)
                        : NSColor(srgbRed: 0.114, green: 0.11, blue: 0.114, alpha: 1)
        label.textColor = isEnabled ? text : text.withAlphaComponent(0.55)
    }

    /// The symbol drawn in a fixed color, as an ordinary (non-template) image. In the title bar macOS blends
    /// template images into the background (vibrancy), which under a light system appearance turns a white icon
    /// into a faint dark one on a dark bar.
    private static func colored(_ symbol: NSImage, _ color: NSColor) -> NSImage {
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = symbol.accessibilityDescription
        return image
    }
}

/// An image view that draws its image as is, never blended into the title bar's background (vibrancy).
private final class OpaqueImageView: NSImageView {
    override var allowsVibrancy: Bool { false }
}
