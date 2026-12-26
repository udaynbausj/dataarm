import AppKit

/// The strip on the Services island's top edge: drag it to change the panel's height.
@MainActor
final class ServicesResizeHandle: NSView {
    /// Positive when the pointer moves down.
    var onDrag: ((CGFloat) -> Void)?
    private var last: CGFloat = 0

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override func mouseDown(with event: NSEvent) { last = event.locationInWindow.y }
    override func mouseDragged(with event: NSEvent) {
        let y = event.locationInWindow.y
        onDrag?(last - y)
        last = y
    }
}
