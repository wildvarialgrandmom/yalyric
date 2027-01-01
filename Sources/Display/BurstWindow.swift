import AppKit
import QuartzCore

/// The shockwave and sparks of one burst. They reach past the overlay's edges,
/// so they get a click-through window of their own that removes itself.
final class BurstWindow: NSWindow {
    static let duration: TimeInterval = 0.7
    static let sparkCount = 16

    /// - Parameter text: the lyric line's text, in screen coordinates
    static func show(around text: NSRect, color: NSColor, em: CGFloat, strength: CGFloat, sparks: Int = sparkCount, seed: Int, over parent: NSWindow) {
        let reach = em * 3.2
        let window = BurstWindow(contentRect: text.insetBy(dx: -reach, dy: -reach),
                                 styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = parent.level
        window.collectionBehavior = parent.collectionBehavior
        window.alphaValue = parent.alphaValue
        let view = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        view.wantsLayer = true
        window.contentView = view
        // Behind the words, so they stay readable
        parent.addChildWindow(window, ordered: .below)
        if let layer = view.layer {
            draw(in: layer, textSize: text.size, color: color.cgColor, em: em, strength: strength, sparks: sparks, seed: seed)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak parent] in
            parent?.removeChildWindow(window)
            window.orderOut(nil)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    private static func draw(in layer: CALayer, textSize: CGSize, color: CGColor, em: CGFloat, strength: CGFloat, sparks: Int, seed: Int) {
        let centre = CGPoint(x: layer.bounds.midX, y: layer.bounds.midY)
        func ellipse(_ width: CGFloat, _ height: CGFloat) -> CGPath {
            CGPath(ellipseIn: CGRect(x: centre.x - width / 2, y: centre.y - height / 2, width: width, height: height), transform: nil)
        }
        func animate(_ layer: CALayer, _ key: String, from: Any, to: Any, _ timing: CAMediaTimingFunctionName = .easeOut) {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: timing)
            layer.add(animation, forKey: key)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.strokeColor = color
        ring.opacity = 0
        let full = ellipse(textSize.width + em * 5, textSize.height + em * 4.5)
        ring.path = full
        layer.addSublayer(ring)
        animate(ring, "path", from: ellipse(textSize.width * 0.35, em * 0.8), to: full)
        animate(ring, "lineWidth", from: em * 0.11, to: 0.5)
        animate(ring, "opacity", from: 0.55 * strength, to: 0)

        for i in 0..<sparks {
            let angle = (Double(i) + 0.4 * PulseMotion.random(i, seed, 3)) / Double(sparks) * 2 * .pi
            let far = 0.85 + 0.15 * PulseMotion.random(i, seed, 4)
            let size = em * CGFloat(0.09 + 0.035 * PulseMotion.random(i, seed, 5))
            let direction = CGPoint(x: cos(angle), y: sin(angle))
            let from = CGPoint(x: centre.x + direction.x * textSize.width * 0.3, y: centre.y + direction.y * textSize.height * 0.3)
            let to = CGPoint(x: centre.x + direction.x * (textSize.width / 2 + em * 2.4) * far,
                             y: centre.y + direction.y * (textSize.height / 2 + em * 2.2) * far)
            let spark = CALayer()
            spark.backgroundColor = color
            spark.bounds = CGRect(x: 0, y: 0, width: size * 1.8, height: size)
            spark.cornerRadius = size * 0.3
            spark.opacity = 0
            spark.position = to
            layer.addSublayer(spark)
            animate(spark, "position", from: NSValue(point: from), to: NSValue(point: to))
            animate(spark, "opacity", from: 0.9 * strength, to: 0, .easeIn)
            animate(spark, "transform.rotation.z", from: angle, to: angle + 2.5 * PulseMotion.random(i, seed, 6))
        }
        CATransaction.commit()
    }
}
