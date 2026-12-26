import AppKit

/// The app icon drawn in code, used when the bundle has no `AppIcon.icns` (`swift run`) and for alerts.
/// The drawing is `IconArt`, the same one that makes the real icon.
@MainActor
enum AppIcon {
    static func image(size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            ctx.scaleBy(x: rect.width / 1024, y: rect.height / 1024)
            IconArt.drawCanvas(ctx, size: 1024)
            ctx.restoreGState()
            return true
        }
    }

    static func installIfMissing() {
        if Bundle.main.url(forResource: "AppIcon", withExtension: "icns") == nil {
            NSApp.applicationIconImage = image(size: 512)
        }
    }
}
