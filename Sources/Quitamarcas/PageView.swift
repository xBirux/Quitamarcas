import PDFKit
import SwiftUI

/// Shows one page, with outlines over the elements that will be removed.
struct PageView: NSViewRepresentable {
    let document: PDFDocument?
    let page: Int
    var outlines: [[CGPoint]] = []
    var onClick: ((CGPoint) -> Void)?

    final class OverlayPDFView: PDFView {
        var outlines: [[CGPoint]] = [] { didSet { overlay.needsDisplay = true } }
        var onClick: ((CGPoint) -> Void)?
        private let overlay = OutlineView()

        /// PDFView caches drawn pages, so outlines live in a layer of their own.
        func installOverlay() {
            overlay.pdfView = self
            overlay.frame = bounds
            overlay.autoresizingMask = [.width, .height]
            addSubview(overlay)
            for name in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged, .PDFViewVisiblePagesChanged] {
                NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: name, object: self)
            }
            if let clip = documentView?.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: clip)
            }
        }

        @objc private func redraw() { overlay.needsDisplay = true }

        override func layout() {
            super.layout()
            redraw()
        }

        // PDFView's inner views take mouse events, so clicks are read before they are dispatched.
        private var monitor: Any?
        private var pressed: NSPoint?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
            guard window != nil, onClick != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.track(event)
                return event
            }
        }

        private func track(_ event: NSEvent) {
            guard event.window === window else { return }
            let p = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseDown {
                pressed = bounds.contains(p) ? p : nil
                return
            }
            guard let start = pressed else { return }
            pressed = nil
            // A drag selects text; it is not a click.
            guard hypot(p.x - start.x, p.y - start.y) < 4, let page = page(for: p, nearest: false) else { return }
            onClick?(convert(p, to: page))
        }
    }

    final class OutlineView: NSView {
        weak var pdfView: OverlayPDFView?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            guard let v = pdfView, let page = v.currentPage else { return }
            NSColor.systemRed.withAlphaComponent(0.18).setFill()
            NSColor.systemRed.setStroke()
            for q in v.outlines where q.count > 2 {
                let path = NSBezierPath()
                for (i, p) in q.enumerated() {
                    let t = convert(v.convert(p, from: page), from: v)
                    if i == 0 { path.move(to: t) } else { path.line(to: t) }
                }
                path.close()
                path.fill()
                path.stroke()
            }
        }
    }

    func makeNSView(context: Context) -> OverlayPDFView {
        let v = OverlayPDFView()
        v.displayMode = .singlePage
        v.displaysPageBreaks = true
        v.autoScales = true
        v.backgroundColor = .underPageBackgroundColor
        v.onClick = onClick
        // Dropped files belong to the window, not to the viewer.
        v.unregisterDraggedTypes()
        return v
    }

    func updateNSView(_ v: OverlayPDFView, context: Context) {
        v.onClick = onClick
        v.outlines = outlines
        if v.document !== document {
            let first = v.document == nil
            v.document = document
            v.autoScales = true
            if first, onClick != nil { v.installOverlay() }
        }
        if let p = document?.page(at: page), v.currentPage != p { v.go(to: p) }
    }
}
