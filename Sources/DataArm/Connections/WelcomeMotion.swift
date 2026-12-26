import AppKit
import QuartzCore

enum WelcomeMotion {
    /// Fades a view in while it rises `distance` points into place. Only animations: the view's own
    /// state is already final, so skipping or cancelling the animation just shows the finished view.
    @MainActor
    static func fadeRise(_ view: NSView, delay: Double, distance: CGFloat, duration: Double) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let begin = CACurrentMediaTime() + delay
        let ease = CAMediaTimingFunction(name: .easeOut)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = duration
        fade.beginTime = begin
        fade.fillMode = .backwards
        fade.timingFunction = ease
        layer.add(fade, forKey: "enter.fade")

        let rise = CABasicAnimation(keyPath: "transform.translation.y")
        rise.fromValue = view.isFlipped ? distance : -distance
        rise.toValue = 0
        rise.duration = duration
        rise.beginTime = begin
        rise.fillMode = .backwards
        rise.timingFunction = ease
        layer.add(rise, forKey: "enter.rise")
    }
}
