import AppKit

extension NSWindow {
    /// Whether a click at this location would reach this window rather than
    /// another RAD window in front of it, such as a popover or the color
    /// panel. Tracking areas keep reporting the pointer under those windows.
    func receivesPointer(at windowPoint: NSPoint) -> Bool {
        guard isVisible else { return true }
        let front = NSWindow.windowNumber(at: convertPoint(toScreen: windowPoint), belowWindowWithWindowNumber: 0)
        return front == windowNumber || NSApp?.window(withWindowNumber: front) == nil
    }
}
