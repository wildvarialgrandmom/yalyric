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
    /// Each piece's ink, from left to right, in points.
    private var ink: [(centre: Double, half: Double)] = []
    private var manners: [PulseMotion.Manner] = []
    /// Where each piece starts in the text, in UTF-16.
    private var starts: [Int] = []
    /// How much more than usual this line moves, for lines that come again.
    var emphasis = 1.0
    private var wordEmphasis: [Double] = []
    private var weights: [Double] = []
    /// The line dropping in word by word, if it is.
    private var stamp: PulseMotion.Stamp?
    /// Pulled together and still, 0...1, while the band has stopped.
    private var hold = 0.0
    private var trembleClock = 0.0
    private var drawnKey: Key?
    private var textWidth: CGFloat = 1
    /// From the top of the view down to the ink, and the ink's height, in points.
    private var inkTop = 0.0
    private var inkHeight = 0.0
    private var content = Content(text: NSAttributedString(), color: .white, em: 24, letterSpacing: 0)

    /// Fades the motion in after a line change and out when it no longer applies.
    private(set) var gain: Double = 0
    private(set) var isAtRest = true

    struct Content {
        var text: NSAttributedString
        var color: NSColor
        var em: CGFloat
        var letterSpacing: CGFloat
        var seed: UInt64 = 0
        var inJapanese = false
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
        meetWords()
    }

    private func meetWords() {
        manners = PulseMotion.manners(count: pieces.count, seed: content.seed)
        let text = content.text.string as NSString
        let words = starts.indices.map { i in
            text.substring(with: NSRange(location: starts[i], length: (i + 1 < starts.count ? starts[i + 1] : text.length) - starts[i]))
        }
        wordEmphasis = PulseMotion.emphasis(words: words)
        weights = PulseMotion.weights(words: words, inJapanese: content.inJapanese)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        redrawIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redrawIfNeeded()
    }

    func restartGain() { gain = 0; hold = 0; endStamp() }

    var wordCount: Int { pieces.count }
    var isStamping: Bool { stamp != nil }

    /// Hides the words and lets them drop in one after another.
    func start(_ stamp: PulseMotion.Stamp) {
        self.stamp = stamp
        isAtRest = false
        showStamp()
    }

    private func endStamp() {
        guard stamp != nil else { return }
        stamp = nil
        showStamp()
    }

    /// Pieces may be cut anew at any moment, so this sets all of them.
    private func showStamp() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, piece) in pieces.enumerated() {
            piece.opacity = stamp.map { Float(PulseMotion.stampOpacity($0.time - Double(i) * $0.stagger)) } ?? 1
        }
        CATransaction.commit()
    }

    // MARK: - Motion

    /// - Parameters:
    ///   - active: whether this line should be moving at all
    ///   - headroom: free space above this view within the window, in points
    ///   - burst: the running burst, if any
    ///   - fill: the label mask's current gradient stops and the unit range they
    ///     span, or nil when the whole line counts as sung
    func advance(_ frame: AudioPulseFrame, dt: TimeInterval, active: Bool, strength: Double, reduceMotion: Bool,
                 headroom: CGFloat = .infinity, burst: PulseMotion.Burst?, fill: (locations: [NSNumber], text: CGRect)?) {
        let step = dt / 0.25
        gain = active ? min(1, gain + step) : max(0, gain - step)
        let amount = gain * strength
        // A line that arrives mid-burst joins it at once; one on its way out lets go
        let burstAmount = (burst?.size ?? 0) * (active ? strength : amount)
        let isHeld = frame.isHeld && active && !reduceMotion && burstAmount == 0
        hold += ((isHeld ? 1 : 0) - hold) * (1 - exp(-dt / (isHeld ? 0.07 : burstAmount > 0 ? 0.03 : 0.2)))
        if hold < 0.005, !isHeld { hold = 0 }
        if stamp != nil {
            stamp!.time += dt
            if reduceMotion || stamp!.isOver(words: pieces.count) { stamp = nil }
            showStamp()
        }
        let resting = (amount == 0 || frame.isSilent) && burstAmount == 0 && hold == 0 && stamp == nil
        if resting && isAtRest { return }
        isAtRest = resting

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        let em = Double(content.em)
        let moving = resting || reduceMotion ? 0 : amount
        let bursting = resting || reduceMotion ? 0 : burstAmount
        if moving == 0 && bursting == 0 && stamp == nil {
            pieces.forEach { $0.transform = CATransform3DIdentity }
            stage.transform = CATransform3DIdentity
            glow.transform = CATransform3DIdentity
        } else {
            // The everyday shimmer stays small so groove and bursts stand out
            let lifts = PulseMotion.lifts(count: pieces.count, bands: frame.bands)
            let free = 1 - hold
            let groove = moving * free * frame.groove * (1 + 0.5 * frame.excitement)
            // What is not ska or punk keeps the gentle swing
            let sure = min(1, frame.groove / 0.7)
            let ska = frame.ska * sure, punk = frame.straight * sure * PulseMotion.drive(beatsPerSecond: frame.beatsPerSecond)
            let swing = groove * max(0, 1 - ska - punk)
            let step = moving * free * (1 + 0.5 * frame.excitement)
            trembleClock += dt * PulseMotion.tremblesPerBeat * (frame.beatsPerSecond > 0 ? frame.beatsPerSecond : PulseMotion.idlePace)
            let trembling = moving * free * Double(frame.energy)
            var poses: [PulseMotion.Pose] = []
            for i in pieces.indices {
                var manner = manners[i]
                if i < wordEmphasis.count {
                    manner.size *= min(PulseMotion.mostEmphasis, emphasis * wordEmphasis[i]) * weights[i]
                }
                manner.size = min(PulseMotion.mostSize, manner.size)
                var pose = PulseMotion.Pose(y: PulseMotion.maxLift * 0.5 * lifts[i] * moving * free)
                func add(_ other: PulseMotion.Pose, _ share: Double) {
                    pose.x += other.x * share
                    pose.y += other.y * share
                }
                add(PulseMotion.tremble(manner, clock: trembleClock), trembling)
                if swing > 0 {
                    add(PulseMotion.groove(piece: i, of: pieces.count, beat: frame.beat, offbeat: frame.offbeat, manner: manner), swing)
                }
                if ska > 0 {
                    add(PulseMotion.skank(piece: i, beat: frame.beat, beatsPerSecond: frame.beatsPerSecond, manner: manner), step * ska)
                }
                // Sideways only into the space this word has; Chinese and Japanese leave little
                let left = i > 0 ? ink[i].centre - ink[i].half - ink[i - 1].centre - ink[i - 1].half : em
                let right = i + 1 < ink.count ? ink[i + 1].centre - ink[i + 1].half - ink[i].centre - ink[i].half : em
                let room = max(0, min(left, right)) / 2 / em
                pose.x = max(-room, min(room, pose.x))
                if let burst, bursting > 0 {
                    let offset = Double((pieces[i].position.x - stage.bounds.midX) / max(1, textWidth / 2))
                    let thrown = PulseMotion.burst(piece: i, offset: max(-1, min(1, offset)), seed: burst.seed,
                                                   time: burst.time, manner: manner)
                    add(thrown, bursting)
                    // A long word growing and turning like a single character would sprawl
                    let size = min(1, em / max(1, 2 * ink[i].half))
                    pose.scale += (thrown.scale - 1) * bursting * size
                    pose.angle += thrown.angle * bursting * size
                }
                if let stamp {
                    let since = stamp.time - Double(i) * stamp.stagger
                    // A word still to come must not push those that have landed
                    let height = since <= 0 ? 0 : PulseMotion.stampHeight(since) * min(1.2, strength / 0.6) * min(1.25, manner.size)
                    pose.y += PulseMotion.stampDrop * height
                    pose.scale += PulseMotion.stampScale * height * min(1, em / max(1, 2 * ink[i].half))
                }
                // The shadow and the line's own swelling need a little too
                let above = Double(headroom) + inkTop - 3 - (pose.scale - 1) * inkHeight / 2
                pose.y = PulseMotion.lift(pose.y * em, room: above) / em
                poses.append(pose)
            }
            // No word may touch the next, nor leave the window, which would cut it off
            let growth = zip(poses, ink).map { pose, ink in
                max(0, (ink.half * cos(pose.angle) + em / 2 * abs(sin(pose.angle))) * pose.scale - ink.half)
            }
            let placed = PulseMotion.keepApart(rest: ink.map(\.centre), halves: ink.map(\.half), shifts: poses.map { $0.x * em },
                                               growth: growth, low: -12, high: Double(stage.bounds.width) + 12)
            for (i, piece) in pieces.enumerated() {
                let pose = poses[i], scale = 1 + (pose.scale - 1) * placed.growth, angle = pose.angle * placed.growth
                var transform = CATransform3DMakeTranslation(placed.shifts[i], pose.y * em, 0)
                if scale != 1 { transform = CATransform3DScale(transform, scale, scale, 1) }
                if angle != 0 { transform = CATransform3DRotate(transform, angle, 0, 0, 1) }
                piece.transform = transform
            }
            let scale = (1 + PulseMotion.maxScale * 0.5 * Double(frame.bass) * moving * free) * (1 - PulseMotion.holdShrink * hold * moving)
            // The punk hit: the whole line down on every beat, flattened a little
            let hit = punk * step * min(PulseMotion.mostEmphasis, emphasis)
                * PulseMotion.press(beat: frame.beat, beatsPerSecond: frame.beatsPerSecond)
            // Held still, the line shrinks towards its middle rather than its foot
            let sink = -PulseMotion.punkHit * hit * em + (1 - scale) * Double(stage.bounds.height) / 2 * hold
            var transform = CATransform3DMakeTranslation(0, sink, 0)
            transform = CATransform3DScale(transform, scale, scale * (1 - PulseMotion.punkSquash * hit), 1)
            if swing > 0 {
                let tilt = PulseMotion.tilt(beat: frame.beat, halfWidth: Double(textWidth / 2) / em) * swing
                transform = CATransform3DRotate(transform, tilt, 0, 0, 1)
            }
            stage.transform = transform
            glow.transform = transform
        }

        // A burst lights the glow once and lets it die away
        let flash = burst.map { !$0.flashes ? 0 : exp(-4 * $0.time) * min(1, $0.time / 0.05) } ?? 0
        // No glow behind words that are still to come
        let landed = stamp.map { min(1, $0.time / ($0.stagger * Double(pieces.count) + 0.1)) } ?? 1
        glow.opacity = resting ? 0 : Float(landed) * Float(min(0.6, PulseMotion.maxGlow * (Double(frame.glow) * amount + flash * burstAmount)))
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
        starts = []
        ink = []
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

        let rows = (0..<context.height).filter { Self.ink(in: context, row: $0) > 0 }
        inkTop = Double(rows.first ?? 0) / Double(scale)
        inkHeight = Double((rows.last ?? 0) - (rows.first ?? 0) + 1) / Double(scale)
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
            let inked = (left..<right).filter { Self.ink(in: context, column: $0) > 0 }
            let from = CGFloat(inked.first ?? left) / scale, to = CGFloat((inked.last ?? right - 1) + 1) / scale
            ink.append((centre: Double(from + to) / 2, half: Double(to - from) / 2))
        }
        meetWords()
        if stamp != nil { showStamp(); isAtRest = false }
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
        // An overlong line shows only the characters that fit, centred
        let typesetter = CTTypesetterCreateWithAttributedString(content.text)
        let shown = CTTypesetterSuggestLineBreak(typesetter, 0, Double(bounds.width - 4))
        let line = CTTypesetterCreateLine(typesetter, CFRange(location: 0, length: shown))
        let textWidth = CTLineGetTypographicBounds(line, nil, nil, nil)
        self.textWidth = min(bounds.width, max(1, textWidth))
        let origin = max(2, (bounds.width - textWidth) / 2)
        let reach = max(1, Int(content.em * scale * 0.12))

        func ink(_ column: Int) -> Int { Self.ink(in: context, column: column) }
        // Leave the empty margins out, so the end pieces turn about their own middle
        guard let first = (0..<width).first(where: { ink($0) > 0 }),
              let last = (0..<width).last(where: { ink($0) > 0 }) else { return [] }
        var cuts = [first]
        starts = [0]
        let places = PulseMotion.wordStarts(in: content.text.string).dropFirst().filter { $0 < shown }
            .map { (Int(((origin + CTLineGetOffsetForStringIndex(line, $0, nil)) * scale).rounded()), $0) }.sorted { $0.0 < $1.0 }
        for (start, index) in places {
            let low = max(cuts.last! + reach, start - reach), high = min(last - reach, start + reach)
            guard low <= high else { continue }
            let best = (low...high).min { (ink($0), abs($0 - start)) < (ink($1), abs($1 - start)) }!
            // Better two characters moving together than one cut in half
            guard ink(best) < Int(content.em * scale * 0.06 * 255) else { continue }
            cuts.append(best)
            starts.append(index)
        }
        cuts.append(last + 1)
        return cuts
    }

    /// How much is drawn in a pixel column.
    private static func ink(in context: CGContext, column: Int) -> Int {
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        return (0..<context.height).reduce(0) { $0 + Int(data[$1 * context.bytesPerRow + column * 4 + 3]) }
    }

    private static func ink(in context: CGContext, row: Int) -> Int {
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        return (0..<context.width).reduce(0) { $0 + Int(data[row * context.bytesPerRow + $1 * 4 + 3]) }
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
    static func maskMargin(em: CGFloat) -> CGFloat { (em * 0.9).rounded(.up) }
}
