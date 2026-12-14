import Cocoa

/// Lightweight helper for showing popovers in both overlay and editor modes.
/// In overlay mode, popovers anchor to an invisible view positioned at the button rect.
/// In editor mode, popovers anchor to the real ToolbarButtonView.
///
/// Popovers are a borderless panel painted with the toolbar colors, not an NSPopover. On
/// macOS 26/27 NSPopover hosts its chrome in SwiftUI (Liquid Glass): an empty popover took
/// ~15 ms to show, content layout doubled that, and the system fade-in added ~150 ms of
/// waiting. The panel is created once and reused, so opening one is a frame change plus an
/// orderFront. Same API as before (show/showAtPoint/dismiss/toggleClosedIfOpen/...); no arrow.
enum PopoverHelper {

    private static var activePanel: PopoverPanel?
    /// Kept after dismissal and reused for the next open.
    private static var spareWindow: PopoverPanel?
    private static var anchorView: NSView?
    /// Created on the first popover so an open popover can follow a later HUD appearance change.
    private static let hudColorObserver: NSObjectProtocol = {
        NotificationCenter.default.addObserver(
            forName: .toolbarColorsDidChange,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                refreshAppearanceIfNeeded()
            }
        }
    }()
    private static var localMouseDownMonitor: Any?
    private static var globalMouseDownMonitor: Any?

    /// Gap between the anchor and the popover, and the minimum distance kept from screen edges.
    private static let anchorGap: CGFloat = 6
    private static let screenMargin: CGFloat = 8

    #if FULINSHOT_BENCH
    static var benchPopoverWindow: NSWindow? { activePanel }
    #endif

    /// Show a popover with the given content view, anchored relative to a rect in the given parent view.
    static func show(_ contentView: NSView, size: NSSize, relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge = .minY) {
        _ = hudColorObserver
        dismiss()

        let panel = spareWindow ?? PopoverPanel()
        spareWindow = panel
        panel.setContent(cursorWrapped(contentView), size: size)
        panel.place(relativeTo: rect, of: view, preferredEdge: preferredEdge, gap: anchorGap, margin: screenMargin)
        panel.present(over: view.window)
        activePanel = panel
        installOutsideClickMonitors()
    }

    /// Show a popover anchored to a specific point in a view (for overlay mode where buttons aren't real views).

    static func showAtPoint(_ contentView: NSView, size: NSSize, at point: NSPoint, in parentView: NSView, preferredEdge: NSRectEdge = .minY) {
        _ = hudColorObserver
        dismiss()

        // Create a tiny invisible anchor view at the point
        let anchor = NSView(frame: NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2))
        parentView.addSubview(anchor)
        anchorView = anchor

        let panel = spareWindow ?? PopoverPanel()
        spareWindow = panel
        panel.setContent(cursorWrapped(contentView), size: size)
        panel.place(relativeTo: anchor.bounds, of: anchor, preferredEdge: preferredEdge, gap: anchorGap, margin: screenMargin)
        panel.present(over: parentView.window)
        activePanel = panel
        installOutsideClickMonitors()
    }

    /// Create the reusable window ahead of the first open (WindowServer allocates its surface
    /// on first order-front). Called shortly after launch.
    static func prewarm() {
        guard activePanel == nil else { return }
        let panel = spareWindow ?? PopoverPanel()
        spareWindow = panel
        panel.prewarm()
    }

    /// Resize the open popover (e.g. the emoji picker shrinking to its search matches),
    /// keeping the edge that touches the anchor fixed.
    static func resizeActive(to size: NSSize) {
        activePanel?.resize(to: size)
    }

    /// Time the most recent popover was dismissed — used to implement
    /// click-the-anchor-to-toggle-closed (the outside click auto-dismisses a
    /// semitransient popover before the button handler runs, so the handler
    /// checks "was one just dismissed?" instead of "is one visible?").
    private(set) static var lastDismissedAt: Date = .distantPast

    static func dismiss() {
        if activePanel != nil { lastDismissedAt = Date() }
        activePanel?.hide()
        activePanel = nil
        removeOutsideClickMonitors()
        anchorView?.removeFromSuperview()
        anchorView = nil
    }

    /// True if a popover was dismissed within the last `seconds` (default 0.25s).
    static func wasRecentlyDismissed(within seconds: TimeInterval = 0.25) -> Bool {
        Date().timeIntervalSince(lastDismissedAt) < seconds
    }

    /// Toggle helper for anchor buttons that open a popover. Clicking the same
    /// button that opened a popover should CLOSE it (and not reopen).
    ///
    /// The catch: a semitransient popover's outside-click monitor fires on the
    /// same mouseDown and dismisses it BEFORE the button's action runs, so by the
    /// time the handler checks `isVisible` it's already false and the handler
    /// would reopen. So we also treat "a popover was just dismissed" as
    /// already-handled. Returns true if the click closed an open/just-closed
    /// popover — callers should `return` early when it does.
    static func toggleClosedIfOpen() -> Bool {
        if isVisible || wasRecentlyDismissed() {
            dismiss()
            return true
        }
        return false
    }

    static var isVisible: Bool { activePanel?.isVisible == true }

    /// Repaint an open popover after the HUD appearance changes.
    static func refreshAppearanceIfNeeded() {
        guard let panel = activePanel, panel.isVisible else { return }
        panel.refreshColors()
        if let content = panel.contentView { markNeedsDisplay(content) }
    }

    private static func markNeedsDisplay(_ view: NSView) {
        view.needsDisplay = true
        for subview in view.subviews {
            markNeedsDisplay(subview)
        }
    }

    static var isMouseInsidePopover: Bool {
        guard let panel = activePanel, panel.isVisible else { return false }
        return panel.frame.contains(NSEvent.mouseLocation)
    }

    /// Wrap content view so the popover always shows an arrow cursor regardless of active tool.
    /// Sets appearance to match toolbar background brightness.
    private static func cursorWrapped(_ contentView: NSView) -> NSView {
        let wrapper = ArrowCursorView(frame: contentView.frame)
        wrapper.appearance = ToolbarLayout.appearance
        contentView.frame.origin = .zero
        wrapper.addSubview(contentView)
        return wrapper
    }

    private static func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseDownMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            if shouldDismiss(forMouseDownAt: NSEvent.mouseLocation) {
                dismiss()
            }
            return event
        }
        globalMouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in
            DispatchQueue.main.async {
                if shouldDismiss(forMouseDownAt: NSEvent.mouseLocation) {
                    dismiss()
                }
            }
        }
    }

    private static func removeOutsideClickMonitors() {
        if let localMouseDownMonitor {
            NSEvent.removeMonitor(localMouseDownMonitor)
            self.localMouseDownMonitor = nil
        }
        if let globalMouseDownMonitor {
            NSEvent.removeMonitor(globalMouseDownMonitor)
            self.globalMouseDownMonitor = nil
        }
    }

    private static func shouldDismiss(forMouseDownAt screenPoint: NSPoint) -> Bool {
        guard let panel = activePanel, panel.isVisible else { return false }
        return !panel.frame.contains(screenPoint)
    }
}

/// NSView that forces the arrow cursor over its entire bounds.
private class ArrowCursorView: NSView {
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }
}

/// Borderless, reusable popover window painted with the toolbar colors.
private final class PopoverPanel: NSPanel {

    private let backgroundView = PopoverBackgroundView()
    private weak var presentingWindow: NSWindow?
    /// Which side of the anchor the panel sits on; decides which edge stays put when resized.
    private var sitsBelowAnchor = true

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        isMovable = false
        contentView = backgroundView
    }

    // Text fields in popovers (hex entry, emoji search) need keyboard focus.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { PopoverHelper.dismiss() }

    func setContent(_ content: NSView, size: NSSize) {
        backgroundView.setContent(content, size: size)
        appearance = ToolbarLayout.appearance
        refreshColors()
        setContentSize(size)
    }

    func refreshColors() {
        appearance = ToolbarLayout.appearance
        backgroundView.appearance = ToolbarLayout.appearance
        backgroundView.refreshColors()
    }

    func place(relativeTo rect: NSRect, of view: NSView, preferredEdge: NSRectEdge, gap: CGFloat, margin: CGFloat) {
        let size = frame.size
        guard let viewWindow = view.window else { return }
        let anchor = viewWindow.convertToScreen(view.convert(rect, to: nil))
        let screen = NSScreen.screens.first { $0.frame.intersects(anchor) }
            ?? viewWindow.screen ?? NSScreen.main
        let bounds = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 4000, height: 4000)).insetBy(dx: margin, dy: margin)

        // Edge names are in the anchor view's coordinates; a flipped view has them upside down.
        var edge = preferredEdge
        if view.isFlipped {
            if edge == .minY { edge = .maxY } else if edge == .maxY { edge = .minY }
        }
        func origin(_ edge: NSRectEdge) -> NSPoint {
            switch edge {
            case .minY: return NSPoint(x: anchor.midX - size.width / 2, y: anchor.minY - gap - size.height)  // below
            case .maxY: return NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + gap)               // above
            case .minX: return NSPoint(x: anchor.minX - gap - size.width, y: anchor.midY - size.height / 2)  // left
            default:    return NSPoint(x: anchor.maxX + gap, y: anchor.midY - size.height / 2)             // right
            }
        }
        func fits(_ o: NSPoint) -> Bool {
            NSRect(origin: o, size: size).insetBy(dx: -0.5, dy: -0.5).intersection(bounds) == NSRect(origin: o, size: size).insetBy(dx: -0.5, dy: -0.5)
        }
        let opposite: NSRectEdge = {
            switch edge {
            case .minY: return .maxY
            case .maxY: return .minY
            case .minX: return .maxX
            default: return .minX
            }
        }()
        var chosen = edge
        var o = origin(edge)
        if !fits(o) {
            let alt = origin(opposite)
            if fits(alt) { o = alt; chosen = opposite }
        }
        sitsBelowAnchor = (chosen == .minY) || (chosen == .minX) || (chosen == .maxX)
        // Keep it on screen whatever side it ended up on.
        o.x = min(max(o.x, bounds.minX), max(bounds.minX, bounds.maxX - size.width))
        o.y = min(max(o.y, bounds.minY), max(bounds.minY, bounds.maxY - size.height))
        setFrameOrigin(o)
    }

    func prewarm() {
        setContent(NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 120)), size: NSSize(width: 200, height: 120))
        setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        alphaValue = 0
        orderFrontRegardless()
        displayIfNeeded()
        orderOut(nil)
        backgroundView.clearContent()
        alphaValue = 1
    }

    func present(over parent: NSWindow?) {
        if let parent {
            presentingWindow = parent
            level = NSWindow.Level(max(parent.level.rawValue, NSWindow.Level.normal.rawValue) + 1)
            collectionBehavior = parent.collectionBehavior.intersection([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
        makeKeyAndOrderFront(nil)
    }

    func resize(to size: NSSize) {
        let old = frame
        backgroundView.resizeContent(to: size)
        var f = old
        f.size = size
        if sitsBelowAnchor { f.origin.y = old.maxY - size.height }  // top edge stays at the anchor
        setFrame(f, display: true)
    }

    func hide() {
        let wasKey = isKeyWindow
        orderOut(nil)
        backgroundView.clearContent()
        if wasKey, let parent = presentingWindow, parent.isVisible { parent.makeKey() }
        presentingWindow = nil
    }
}

private final class PopoverBackgroundView: NSView {
    private var content: NSView?
    private let cornerRadius: CGFloat = 10

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        refreshColors()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refreshColors() {
        layer?.backgroundColor = ToolbarLayout.bgColor.cgColor
        layer?.borderColor = ToolbarLayout.iconColor.withAlphaComponent(0.14).cgColor
    }

    func setContent(_ view: NSView, size: NSSize) {
        clearContent()
        content = view
        view.frame = NSRect(origin: .zero, size: size)
        addSubview(view)
        setFrameSize(size)
    }

    func resizeContent(to size: NSSize) {
        setFrameSize(size)
        content?.frame = NSRect(origin: .zero, size: size)
    }

    func clearContent() {
        content?.removeFromSuperview()
        content = nil
    }
}

