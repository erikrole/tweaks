import AppKit

/// The latest screenshot in the bottom-right corner: drag it into another app, or click to
/// open it in Preview. It never takes focus and is thrown away when its time is up.
@MainActor
enum ScreenshotThumbnail {
    static let duration: TimeInterval = 60
    private static let margin: CGFloat = 16
    private static var panel: NSPanel?
    private static var timer: Timer?

    static func show(_ shot: Screenshot) {
        dismiss()
        let view = ScreenshotThumbnailView(shot)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: view.frame.size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // No shadow, as in HUD: a clear panel with one keeps the window server redrawing it.
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        // Keeps the thumbnail out of the next capture where macOS honors it.
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = view
        let cursor = NSEvent.mouseLocation
        if let frame = (NSScreen.screens.first { $0.frame.contains(cursor) } ?? NSScreen.main)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.maxX - view.frame.width - margin, y: frame.minY + margin))
        }
        self.panel = panel
        panel.orderFrontRegardless()
        armTimer()
    }

    static func dismiss() {
        holdOpen()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }

    /// The thumbnail stays while the pointer is over it or a drag is under way.
    static func holdOpen() {
        timer?.invalidate()
        timer = nil
    }

    static func armTimer() {
        holdOpen()
        guard panel != nil else { return }
        let timer = Timer(timeInterval: duration, repeats: false) { _ in MainActor.assumeIsolated { dismiss() } }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}

@MainActor
final class ScreenshotThumbnailView: NSView, NSDraggingSource {
    private static let maximum = NSSize(width: 240, height: 160)
    private static let minimum = NSSize(width: 96, height: 64)
    private static let inset: CGFloat = 5
    private let url: URL
    private let image: NSImage
    private let closeButton = NSButton()
    private var pressed: NSPoint?

    /// Fits the image inside the maximum without enlarging it, and keeps slivers clickable.
    static func size(for pixels: NSSize) -> NSSize {
        guard pixels.width > 0, pixels.height > 0 else { return minimum }
        let scale = min(maximum.width / pixels.width, maximum.height / pixels.height, 1)
        return NSSize(width: max((pixels.width * scale).rounded(), minimum.width),
                      height: max((pixels.height * scale).rounded(), minimum.height))
    }

    init(_ shot: Screenshot) {
        url = shot.url
        let pixels = NSSize(width: shot.thumbnail.width, height: shot.thumbnail.height)
        image = NSImage(cgImage: shot.thumbnail, size: pixels)
        super.init(frame: NSRect(origin: .zero, size: Self.size(for: pixels)))
        toolTip = "Drag into another app, or click to open in Preview"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Screenshot copied. Open in Preview")
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")
        closeButton.symbolConfiguration = .init(pointSize: 17, weight: .regular).applying(.init(paletteColors: [.white, .black.withAlphaComponent(0.75)]))
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(close)
        closeButton.isHidden = true
        closeButton.frame = NSRect(x: 7, y: bounds.height - 29, width: 22, height: 22)
        addSubview(closeButton)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 1).setFill()
        card.fill()
        NSColor.white.withAlphaComponent(0.25).setStroke()
        card.stroke()
        let area = bounds.insetBy(dx: Self.inset, dy: Self.inset)
        let scale = min(area.width / image.size.width, area.height / image.size.height, 1)
        let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let target = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: target, xRadius: 6, yRadius: 6).addClip()
        image.draw(in: target)
        NSGraphicsContext.restoreGraphicsState()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { closeButton.isHidden = false; ScreenshotThumbnail.holdOpen() }
    override func mouseExited(with event: NSEvent) { closeButton.isHidden = true; ScreenshotThumbnail.armTimer() }
    override func mouseDown(with event: NSEvent) { pressed = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressed, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return }
        pressed = nil
        guard fileStillExists() else { return }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        ScreenshotThumbnail.holdOpen()
        beginDraggingSession(with: [item], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        guard pressed != nil else { return }
        pressed = nil
        openInPreview()
    }

    override func accessibilityPerformPress() -> Bool { openInPreview(); return true }

    /// Copy only, so a drop on a Finder window never moves the saved file.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if operation.isEmpty { ScreenshotThumbnail.armTimer() } else { ScreenshotThumbnail.dismiss() }
    }

    private func openInPreview() {
        guard fileStillExists() else { return }
        if let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
            NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
        ScreenshotThumbnail.dismiss()
    }

    private func fileStillExists() -> Bool {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        ScreenshotThumbnail.dismiss()
        HUD.show("That screenshot was moved or deleted", symbol: "photo", duration: 3)
        return false
    }

    @objc private func close() { ScreenshotThumbnail.dismiss() }
}
