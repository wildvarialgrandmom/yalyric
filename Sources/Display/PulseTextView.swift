import AppKit
import QuartzCore
import Accelerate

/// Draws a lyric line in pieces that can float with the music.
///
/// It sits inside the line's label, which then draws nothing itself, so the
/// label's karaoke mask, opacity and transition keep applying unchanged. The
/// pieces are cut from one picture of the label's own rendering: at rest they
/// add up to exactly that picture, whatever the script, kerning or truncation.
final class PulseTextView: NSView {
    private let glow = CALayer()
    private let glowMask = CAGradientLayer()
    private let shadowHost = NSView()
    private let stage = CALayer()
    private var pieces: [CALayer] = []
    private var drawnKey: Key?
    private var content = Content(text: NSAttributedString(), color: .white, em: 24, letterSpacing: 0)

    /// Fades the motion in after a line change and out when it no longer applies.
    private(set) var gain: Double = 0
    private(set) var isAtRest = true

    struct Content {
        var text: NSAttributedString
        var color: NSColor
        var em: CGFloat
        var letterSpacing: CGFloat
    }

    private struct Key: Equatable {
        var text: NSAttributedString
        var size: CGSize
        var scale: CGFloat
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        clipsToBounds = false
        shadowHost.wantsLayer = true
        shadowHost.autoresizingMask = [.width, .height]
        shadowHost.frame = bounds
        glow.opacity = 0
        glow.mask = glowMask
        glowMask.colors = [NSColor.white.cgColor, NSColor.white.cgColor, NSColor.clear.cgColor, NSColor.clear.cgColor]
        glowMask.locations = [0, 1, 1, 1]
        layer?.addSublayer(glow)
        addSubview(shadowHost)
        shadowHost.layer?.addSublayer(stage)
        // Bottom centre of the text, so a beat makes the line grow upwards
        stage.anchorPoint = CGPoint(x: 0.5, y: 0)
        glow.anchorPoint = CGPoint(x: 0.5, y: 0)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ content: Content, shadow: NSShadow) {
        self.content = content
        shadowHost.shadow = shadow
        redrawIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        redrawIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redrawIfNeeded()
    }

    func restartGain() { gain = 0 }

    // MARK: - Motion

    /// - Parameters:
    ///   - active: whether this line should be moving at all
    ///   - fill: the label mask's current gradient stops and the unit range they
    ///     span, or nil when the whole line counts as sung
    func advance(_ frame: AudioPulseFrame, dt: TimeInterval, active: Bool, strength: Double,
                 reduceMotion: Bool, fill: (locations: [NSNumber], text: CGRect)?) {
        let step = dt / 0.25
        gain = active ? min(1, gain + step) : max(0, gain - step)
        let amount = gain * strength
        let resting = amount == 0 || frame.isSilent
        if resting && isAtRest { return }
        isAtRest = resting

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let moving = resting || reduceMotion ? 0 : amount
        let lift = PulseMotion.maxLift * Double(content.em) * moving
        let lifts = PulseMotion.lifts(count: pieces.count, bands: frame.bands)
        for (piece, height) in zip(pieces, lifts) {
            piece.transform = lift == 0 ? CATransform3DIdentity : CATransform3DMakeTranslation(0, lift * height, 0)
        }
        let scale = 1 + PulseMotion.maxScale * Double(frame.bass) * moving
        let transform = moving == 0 ? CATransform3DIdentity : CATransform3DMakeScale(scale, scale, 1)
        stage.transform = transform
        glow.transform = transform

        glow.opacity = resting ? 0 : Float(PulseMotion.maxGlow * Double(frame.energy) * amount)
        if glow.opacity > 0 {
            glowMask.frame = glow.bounds
            if let fill, glow.bounds.width > 0 {
                // The label's mask spans the text; this one spans the glow's margins too
                let inset = glow.frame.minX
                glowMask.startPoint = CGPoint(x: (fill.text.minX - inset) / glow.bounds.width, y: 0.5)
                glowMask.endPoint = CGPoint(x: (fill.text.maxX - inset) / glow.bounds.width, y: 0.5)
                glowMask.locations = fill.locations
            } else {
                glowMask.startPoint = CGPoint(x: 0, y: 0.5)
                glowMask.endPoint = CGPoint(x: 1, y: 0.5)
                glowMask.locations = [0, 1, 1, 1]
            }
        }
    }

    // MARK: - Drawing

    private func redrawIfNeeded() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = Key(text: content.text, size: bounds.size, scale: scale)
        guard key != drawnKey else { return }
        drawnKey = key

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        pieces.forEach { $0.removeFromSuperlayer() }
        pieces = []
        glow.contents = nil
        stage.transform = CATransform3DIdentity
        glow.transform = CATransform3DIdentity
        isAtRest = true
        glow.opacity = 0
        stage.bounds = CGRect(origin: .zero, size: bounds.size)
        stage.position = CGPoint(x: bounds.midX, y: 0)

        guard content.text.length > 0, bounds.width >= 1, bounds.height >= 1,
              let context = Self.bitmap(size: bounds.size, scale: scale, space: window?.colorSpace?.cgColorSpace)
        else { return }
        drawText(in: context)
        guard let picture = context.makeImage() else { return }

        let cuts = cutColumns(context: context, scale: scale)
        let width = CGFloat(context.width)
        for (left, right) in zip(cuts, cuts.dropFirst()) {
            let piece = CALayer()
            piece.contents = picture
            piece.contentsScale = scale
            piece.contentsRect = CGRect(x: CGFloat(left) / width, y: 0, width: CGFloat(right - left) / width, height: 1)
            piece.frame = CGRect(x: CGFloat(left) / scale, y: bounds.height - CGFloat(context.height) / scale,
                                 width: CGFloat(right - left) / scale, height: CGFloat(context.height) / scale)
            piece.edgeAntialiasingMask = []
            stage.addSublayer(piece)
            pieces.append(piece)
        }
        drawGlow(from: picture, scale: scale)
    }

    private static func bitmap(size: CGSize, scale: CGFloat, space: CGColorSpace?) -> CGContext? {
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        func make(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)),
                      bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        }
        return space.flatMap(make) ?? make(CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    /// Through the same kind of cell the label uses, so the glyphs land in the same place.
    private func drawText(in context: CGContext) {
        let cell = NSTextFieldCell(textCell: "")
        cell.isBezeled = false
        cell.isBordered = false
        cell.drawsBackground = false
        cell.alignment = .center
        cell.lineBreakMode = .byTruncatingTail
        cell.usesSingleLineMode = false
        cell.attributedStringValue = content.text
        cell.textColor = content.color
        let scale = CGFloat(context.width) / bounds.width
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        cell.draw(withFrame: bounds, in: superview ?? self)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Pixel columns to cut at: near each piece's start, in the emptiest column
    /// around, so a cut does not run through a stroke.
    private func cutColumns(context: CGContext, scale: CGFloat) -> [Int] {
        let width = context.width
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return [0, width] }
        let line = CTLineCreateWithAttributedString(content.text)
        // An overlong line is truncated from the left edge instead of centred
        let textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        let origin = max(2, (bounds.width - textWidth) / 2)
        let reach = max(1, Int(content.em * scale * 0.12))

        func ink(_ column: Int) -> Int {
            var sum = 0
            for row in 0..<context.height { sum += Int(data[row * context.bytesPerRow + column * 4 + 3]) }
            return sum
        }
        var cuts = [0]
        let starts = PulseMotion.pieceStarts(in: content.text.string).dropFirst()
            .map { Int(((origin + CTLineGetOffsetForStringIndex(line, $0, nil)) * scale).rounded()) }.sorted()
        for start in starts {
            let low = max(cuts.last! + reach, start - reach), high = min(width - reach, start + reach)
            guard low <= high else { continue }
            let best = (low...high).min { (ink($0), abs($0 - start)) < (ink($1), abs($1 - start)) }!
            cuts.append(best)
        }
        cuts.append(width)
        return cuts
    }

    /// A soft copy of the text behind it, in the same colour.
    private func drawGlow(from picture: CGImage, scale: CGFloat) {
        let margin = (content.em * 0.35).rounded(.up)
        let half = scale / 2  // blurred anyway, so half the resolution will do
        let size = CGSize(width: bounds.width + margin * 2, height: bounds.height + margin * 2)
        guard let context = Self.bitmap(size: size, scale: half, space: picture.colorSpace) else { return }
        context.draw(picture, in: CGRect(x: margin * half, y: margin * half,
                                         width: bounds.width * half, height: bounds.height * half))
        guard let data = context.data else { return }
        let side = UInt32(max(3, Int(content.em * half * 0.28))) | 1
        var source = vImage_Buffer(data: data, height: vImagePixelCount(context.height),
                                   width: vImagePixelCount(context.width), rowBytes: context.bytesPerRow)
        guard let scratch = calloc(context.height, context.bytesPerRow) else { return }
        defer { free(scratch) }
        var target = vImage_Buffer(data: scratch, height: source.height, width: source.width, rowBytes: source.rowBytes)
        vImageTentConvolve_ARGB8888(&source, &target, nil, 0, 0, side, side, nil, vImage_Flags(kvImageEdgeExtend))
        vImageTentConvolve_ARGB8888(&target, &source, nil, 0, 0, side, side, nil, vImage_Flags(kvImageEdgeExtend))
        glow.contents = context.makeImage()
        glow.bounds = CGRect(origin: .zero, size: size)
        glow.position = CGPoint(x: bounds.midX, y: -margin)
    }

    /// Room the motion needs around the text, for the label's own mask.
    static func maskMargin(em: CGFloat) -> CGFloat { (em * 0.35).rounded(.up) }
}
