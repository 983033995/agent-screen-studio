import AppKit

/// All rectangles returned here are display-local logical points, measured from the top left.
@MainActor
final class StudioRegionPicker {
    private var panels: [NSPanel] = []
    private var finish: ((CGDirectDisplayID, CGRect) -> Void)?
    var isPresented: Bool { !panels.isEmpty }

    static func selection(from anchor: CGPoint, to tip: CGPoint, in bounds: CGRect) -> CGRect {
        CGRect(x: min(anchor.x, tip.x), y: min(anchor.y, tip.y),
               width: abs(tip.x - anchor.x), height: abs(tip.y - anchor.y)).integral.intersection(bounds)
    }

    func present(onSelection: @escaping (CGDirectDisplayID, CGRect) -> Void) {
        guard !isPresented else { return }
        finish = onSelection
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let panel = SelectionPanel(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.setFrame(screen.frame, display: false)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isReleasedWhenClosed = false
            let overlay = SelectionOverlay(frame: CGRect(origin: .zero, size: screen.frame.size))
            overlay.onCancel = { [weak self] in self?.dismiss() }
            overlay.onSelect = { [weak self] rect in
                guard let self else { return }
                let callback = self.finish
                self.dismiss()
                callback?(number.uint32Value, rect)
            }
            panel.contentView = overlay
            panel.makeFirstResponder(overlay)
            panels.append(panel)
            panel.orderFrontRegardless()
        }
        panels.first?.makeKey()
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(dismiss), name: NSApplication.didResignActiveNotification, object: nil)
    }

    @objc func dismiss() {
        NotificationCenter.default.removeObserver(self)
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        finish = nil
    }
}

private final class SelectionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class SelectionOverlay: NSView {
    var onSelect: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    private var anchor: CGPoint?
    private var selection: CGRect = .zero
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onCancel?() } else { super.keyDown(with: event) }
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        anchor = convert(event.locationInWindow, from: nil)
        selection = .zero
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let anchor else { return }
        let tip = convert(event.locationInWindow, from: nil)
        selection = StudioRegionPicker.selection(from: anchor, to: tip, in: bounds)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        anchor = nil
        if selection.width >= 2, selection.height >= 2 { onSelect?(selection) }
    }
    override func draw(_ dirtyRect: CGRect) {
        let mask = NSBezierPath(rect: bounds)
        if !selection.isEmpty { mask.appendRect(selection) }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.42).setFill()
        mask.fill()
        NSColor.white.setStroke()
        if !selection.isEmpty { NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5)).stroke() }
        let label = selection.isEmpty ? "拖动框选并开始录制 · Esc 取消" : "\(Int(selection.width)) × \(Int(selection.height)) pt"
        label.draw(at: CGPoint(x: 24, y: 30), withAttributes: [
            .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.white, .backgroundColor: NSColor.black.withAlphaComponent(0.55)
        ])
    }
}
