import AppKit

/// The size of the Installation Assistant's window.
enum AssistantWindow {
    static let width: CGFloat = 920 // four tiles in a row
    static let height: CGFloat = 580
    /// Small screens leave less than `height` above the Dock. The pages scroll then; the buttons stay in view.
    static let minHeight: CGFloat = 460

    /// `frame`, moved and made lower until it is inside the visible part of the screen. `titleBar` is what the
    /// window has besides its content.
    static func fitted(_ frame: NSRect, titleBar: CGFloat, visible: NSRect) -> NSRect {
        var new = frame
        new.size.height = min(frame.height, max(visible.height, minHeight + titleBar))
        // The top as it was, if that is in view; the title bar and the left edge matter most.
        new.origin.y = frame.maxY - new.height
        new.origin.y = min(max(new.origin.y, visible.minY), visible.maxY - new.height)
        new.origin.x = max(min(frame.minX, visible.maxX - new.width), visible.minX)
        return new
    }

    @MainActor static func fit(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let content = window.contentLayoutRect.height
        let new = fitted(window.frame, titleBar: window.frame.height - content, visible: visible)
        if new != window.frame { window.setFrame(new, display: true) }
    }
}
