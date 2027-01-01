import AppKit
import QuartzCore

/// Three dots that light up in turn across an instrumental break, so the
/// overlay says "music playing, next line in this long" without a countdown.
final class InterludeDotsView: NSView {
    private let dots = (0..<3).map { _ in CALayer() }
    private var diameter: CGFloat = 7
    static let restOpacity: Float = 0.3

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dots.forEach {
            $0.opacity = Self.restOpacity
            layer?.addSublayer($0)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: diameter * 5.2, height: diameter)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, dot) in dots.enumerated() {
            dot.frame = CGRect(x: CGFloat(i) * diameter * 2.1, y: 0, width: diameter, height: diameter)
            dot.cornerRadius = diameter / 2
        }
        CATransaction.commit()
    }

    func apply(color: NSColor, shadow: NSShadow, fontSize: CGFloat) {
        diameter = max(5, (fontSize * 0.28).rounded())
        for dot in dots {
            dot.backgroundColor = color.cgColor
            dot.shadowColor = (shadow.shadowColor ?? .black).cgColor
            dot.shadowOpacity = 1
            dot.shadowRadius = shadow.shadowBlurRadius / 2
            dot.shadowOffset = shadow.shadowOffset
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    static func opacity(dot index: Int, progress: Double) -> Float {
        let lit = min(1, max(0, progress * 3 - Double(index)))
        return restOpacity + (1 - restOpacity) * Float(lit)
    }

    /// Called once per poll; the fade bridges the gap to the next one.
    func update(progress: Double) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.5)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        for (i, dot) in dots.enumerated() { dot.opacity = Self.opacity(dot: i, progress: progress) }
        CATransaction.commit()
    }
}
