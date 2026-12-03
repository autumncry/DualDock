import AppKit

/// Separate sibling buttons keep the close target independent of thumbnail activation.
@MainActor
final class WindowPreviewCardView: NSView {
    let thumbnailButton = PreviewActivationButton()
    let closeButton = PreviewCloseButton()
    let titleLabel: NSTextField
    private let artwork = NSImageView()
    private var pointerTracking: NSTrackingArea?
    private(set) var showsHoverBorder = false {
        didSet { if oldValue != showsHoverBorder { needsDisplay = true } }
    }
    var onActivate: (() -> Void)?
    var onClose: (() -> Void)?

    init(title: String, image: NSImage, canClose: Bool) {
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: NSRect(x: 0, y: 0, width: 192, height: 140))
        artwork.image = image
        artwork.imageScaling = .scaleProportionallyUpOrDown
        artwork.setAccessibilityElement(false)
        addSubview(artwork)
        thumbnailButton.title = ""
        thumbnailButton.isTransparent = true
        thumbnailButton.isBordered = false
        thumbnailButton.target = self
        thumbnailButton.action = #selector(activatePreview)
        thumbnailButton.toolTip = title
        thumbnailButton.setAccessibilityLabel(L("切换到 \(title)", "Switch to \(title)"))

        titleLabel.font = .systemFont(ofSize: 11)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.alignment = .center
        addSubview(titleLabel)
        // The clickable target includes the image, its letterbox and its title.
        // The close control is the only sibling above the transparent button.
        addSubview(thumbnailButton)

        closeButton.target = self
        closeButton.action = #selector(closePreview)
        closeButton.toolTip = L("关闭窗口", "Close Window")
        closeButton.setAccessibilityLabel(L("关闭窗口：\(title)", "Close \(title)"))
        closeButton.isHidden = !canClose
        closeButton.isEnabled = canClose
        addSubview(closeButton)
        layout()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerTracking = area
        if let window, window.isVisible { trackPointer(at: window.mouseLocationOutsideOfEventStream) }
        else { showsHoverBorder = false }
    }

    override func mouseEntered(with event: NSEvent) { trackPointer(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { trackPointer(at: event.locationInWindow) }

    private func trackPointer(at point: NSPoint) {
        showsHoverBorder = bounds.intersection(visibleRect).contains(convert(point, from: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard showsHoverBorder else { return }
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 7, yRadius: 7)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        outline.fill()
        NSColor.controlAccentColor.setStroke()
        outline.lineWidth = 2.5
        outline.stroke()
    }

    var thumbnailContentFrame: NSRect {
        let box = artwork.frame
        guard let image = artwork.image, image.size.width > 0, image.size.height > 0 else { return box }
        let scale = min(box.width / image.size.width, box.height / image.size.height)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        return NSRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    override func layout() {
        super.layout()
        thumbnailButton.frame = bounds
        artwork.frame = NSRect(x: 4, y: 26, width: max(0, bounds.width - 8), height: 108)
        titleLabel.frame = NSRect(x: 4, y: 5, width: max(0, bounds.width - 8), height: 18)
        let image = thumbnailContentFrame
        let side: CGFloat = 22
        closeButton.frame = NSRect(x: max(0, image.maxX - side - 3),
                                   y: min(bounds.height - side, image.maxY - side - 3),
                                   width: side, height: side)
    }

    @objc private func activatePreview() { onActivate?() }
    @objc private func closePreview() {
        guard closeButton.isEnabled, !closeButton.isHidden else { return }
        onClose?()
    }

    func showIssue(_ text: String, detail: String, disableClose: Bool = false) {
        titleLabel.stringValue = text
        titleLabel.toolTip = detail
        thumbnailButton.toolTip = detail
        if disableClose {
            closeButton.isEnabled = false
            closeButton.isHidden = true
        }
    }
}

@MainActor
final class PreviewActivationButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class PreviewCloseButton: NSButton {
    private var mouseInside = false
    private var hoverTracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        setButtonType(.momentaryChange)
        isBordered = false
        title = ""
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        hoverTracking = area
        addTrackingArea(area)
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { mouseInside = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { mouseInside = false; needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let circle = bounds.insetBy(dx: 1, dy: 1)
        let outline = NSBezierPath(ovalIn: circle)
        (mouseInside || isHighlighted ? NSColor.systemRed : NSColor.black.withAlphaComponent(0.68)).setFill()
        outline.fill()
        NSColor.white.withAlphaComponent(0.35).setStroke()
        outline.lineWidth = 0.5
        outline.stroke()
        let cross = NSBezierPath()
        let radius: CGFloat = 3.2
        cross.move(to: NSPoint(x: bounds.midX - radius, y: bounds.midY - radius))
        cross.line(to: NSPoint(x: bounds.midX + radius, y: bounds.midY + radius))
        cross.move(to: NSPoint(x: bounds.midX - radius, y: bounds.midY + radius))
        cross.line(to: NSPoint(x: bounds.midX + radius, y: bounds.midY - radius))
        cross.lineWidth = 1.5
        cross.lineCapStyle = .round
        NSColor.white.setStroke()
        cross.stroke()
    }
}
