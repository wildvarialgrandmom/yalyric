import Foundation
import NaturalLanguage

/// Maps an `AudioPulseFrame` onto a line of text. Pure, so it can be tested.
enum PulseMotion {
    static let maxLift = 0.10   // em
    static let maxScale = 0.03
    static let maxGlow = 0.35

    /// How high each piece of text floats, 0...1. Bass sits in the middle and
    /// treble spreads to both ends; neighbours are blended so the line moves
    /// like water rather than like meter bars.
    static func lifts(count: Int, bands: [Float]) -> [Double] {
        guard count > 0, !bands.isEmpty else { return [] }
        let centre = Double(count - 1) / 2
        let reach = Double(bands.count) / max(1, centre + 0.5)
        var lifts = (0..<count).map { i -> Double in
            // Every band is heard by someone: average the stretch this piece covers
            let distance = abs(Double(i) - centre)
            let low = Int(max(0, distance - 0.5) * reach)
            let high = min(bands.count, max(low + 1, Int(((distance + 0.5) * reach).rounded())))
            let covered = bands[min(low, bands.count - 1)..<max(high, min(low, bands.count - 1) + 1)]
            return Double(covered.reduce(0, +)) / Double(covered.count)
        }
        for _ in 0..<2 {
            lifts = lifts.indices.map { i in
                let left = lifts[max(0, i - 1)], right = lifts[min(count - 1, i + 1)]
                return left * 0.25 + lifts[i] * 0.5 + right * 0.25
            }
        }
        return lifts
    }

    /// Where the text may be cut, as UTF-16 offsets of each word's start. Words
    /// are split at spaces, and in Chinese and Japanese where the language
    /// splits them. Punctuation stays with the word before it.
    static func wordStarts(in text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        func standsAlone(_ character: Character) -> Bool {
            let scalar = character.unicodeScalars.first!
            return LineFillPacing.isIdeographOrKana(scalar) || scalar.properties.isEmojiPresentation
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var found = tokenizer.tokens(for: text.startIndex..<text.endIndex).map(\.lowerBound)
        // Emoji are not words to the tokenizer
        found += text.indices.filter { text[$0].unicodeScalars.first!.properties.isEmojiPresentation }
        var starts: [Int] = []
        for token in Set(found).sorted() {
            // An opening bracket or quote belongs to the word it opens
            var index = token
            while index > text.startIndex {
                let before = text[text.index(before: index)]
                guard !before.isWhitespace, !before.isLetter, !before.isNumber, !standsAlone(before) else { break }
                index = text.index(before: index)
            }
            if index > text.startIndex, !text[text.index(before: index)].isWhitespace { index = token }
            if index > text.startIndex {
                // "well-known" and "don't" are one word; 夜空 and に are two without a space
                let before = text[text.index(before: index)]
                guard before.isWhitespace || standsAlone(before) || standsAlone(text[index])
                        || "、。，！？・…「」『』（）".contains(before) else { continue }
            }
            starts.append(index.utf16Offset(in: text))
        }
        if starts.isEmpty { return [0] }
        starts[0] = 0
        return starts
    }
}

// MARK: - Every word its own way of moving

extension PulseMotion {
    /// How one word differs from the others. All are drawn from bell curves, so
    /// most words move much alike and a few stand out.
    struct Manner: Equatable {
        var angle = 0.0   // radians from straight up
        var rate = 1.0    // of the tremble only: the beat is shared
        var size = 1.0
        var phase = 0.0   // beats
    }

    static let angleSpread = 18.0 * .pi / 180
    static let rateSpread = 0.08
    static let sizeSpread = 0.12
    static let phaseSpread = 0.08

    /// The same song and line always give the same words the same manners.
    static func seed(track: String, line: Int) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in track.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return mixed(hash ^ UInt64(bitPattern: Int64(line)))
    }

    static func manners(count: Int, seed: UInt64) -> [Manner] {
        (0..<count).map { word in
            var state = mixed(seed &+ UInt64(word) &* 0x9e37_79b9_7f4a_7c15)
            func uniform() -> Double {
                state = mixed(state &+ 0x9e37_79b9_7f4a_7c15)
                return (Double(state >> 11) + 0.5) / Double(1 << 53)
            }
            /// A normal draw, taken again if it lands beyond two deviations.
            func normal() -> Double {
                while true {
                    let value = (-2 * log(uniform())).squareRoot() * cos(2 * .pi * uniform())
                    if abs(value) <= 2 { return value }
                }
            }
            return Manner(angle: angleSpread * normal(), rate: 1 + rateSpread * normal(),
                          size: 1 + sizeSpread * normal(), phase: phaseSpread * normal())
        }
    }

    private static func mixed(_ value: UInt64) -> UInt64 {
        var hash = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
        hash = (hash ^ (hash >> 27)) &* 0x94d0_49bb_1331_11eb
        return hash ^ (hash >> 31)
    }

    static let tremble = 0.035          // em
    static let tremblesPerBeat = 2.0
    /// Pace of the tremble while no beat is known, in beats per second.
    static let idlePace = 2.0

    /// A small quiver on top, at each word's own pace. `clock` counts the
    /// trembles of an average word; it never jumps when the tempo changes.
    static func tremble(_ manner: Manner, clock: Double) -> Pose {
        let along = tremble * manner.size * sin(2 * .pi * (clock * manner.rate + manner.phase * 4))
        return Pose(x: along * sin(manner.angle), y: along * cos(manner.angle))
    }

    /// Keeps a word below the top of the window. Up to half the room nothing
    /// changes; above, it gets closer and closer to the edge without reaching it.
    static func lift(_ wanted: Double, room: Double) -> Double {
        let free = max(0, room) / 2
        guard wanted > free else { return min(wanted, room) }
        guard free > 0 else { return room }
        return free + free * (1 - exp(-(wanted - free) / free))
    }

    /// Moves words apart just enough that none touch, working outwards from the
    /// middle, and keeps the line between `low` and `high`.
    /// - Parameters:
    ///   - rest: each word's centre at rest, left to right
    ///   - halves: half of each word's width at rest
    ///   - shifts: where each word wants to go
    ///   - growth: how much wider each half wants to get
    /// - Returns: the shifts to use, and how much of the growth there is room for
    static func keepApart(rest: [Double], halves: [Double], shifts: [Double], growth: [Double],
                          low: Double, high: Double) -> (shifts: [Double], growth: Double) {
        guard !rest.isEmpty else { return ([], 0) }
        // Words that already touch at rest may keep touching
        let apart = zip(rest, rest.dropFirst()).enumerated().map { i, pair in
            min(halves[i] + halves[i + 1], pair.1 - pair.0)
        }
        let low = min(low, rest.first! - halves.first!), high = max(high, rest.last! + halves.last!)
        let used = halves.first! + halves.last! + apart.reduce(0, +)
        let wanted = 2 * growth.reduce(0, +)
        let share = wanted > 0 ? min(1, max(0, high - low - used) / wanted) : 1
        let distances = apart.indices.map { apart[$0] + share * (growth[$0] + growth[$0 + 1]) }

        var centres = zip(rest, shifts).map { $0 + $1 }
        let middle = centres.count / 2
        for i in stride(from: middle + 1, to: centres.count, by: 1) { centres[i] = max(centres[i], centres[i - 1] + distances[i - 1]) }
        for i in stride(from: middle - 1, through: 0, by: -1) { centres[i] = min(centres[i], centres[i + 1] - distances[i]) }
        var limit = high - halves.last! - share * growth.last!
        for i in centres.indices.reversed() {
            centres[i] = min(centres[i], limit)
            if i > 0 { limit = centres[i] - distances[i - 1] }
        }
        limit = low + halves.first! + share * growth.first!
        for i in centres.indices {
            centres[i] = max(centres[i], limit)
            if i < distances.count { limit = centres[i] + distances[i] }
        }
        return (zip(centres, rest).map { $0 - $1 }, share)
    }
}

// MARK: - Groove and bursts

extension PulseMotion {
    /// Where one piece of text is, relative to rest. Distances in em, y up.
    struct Pose: Equatable {
        var x = 0.0
        var y = 0.0
        var scale = 1.0
        var angle = 0.0  // radians
    }

    static let sway = 0.10        // em
    static let tilt = 1.2         // degrees
    static let hop = 0.14         // em
    /// How far the wave trails from the first word to the last, in beats.
    static let waveDelay = 0.35

    /// Each word swings along its own direction, once every two beats, a little
    /// after the word before it. When the accents fall between beats, odd and
    /// even words take turns hopping on them, like skanking. Locked to the beat:
    /// however long the song, words never drift out of time.
    static func groove(piece: Int, of count: Int, beat: Double, offbeat: Double, manner: Manner = Manner()) -> Pose {
        let along = count > 1 ? Double(piece) / Double(count - 1) : 0
        var reach = sway * cos(.pi * (beat - waveDelay * along - manner.phase))
        let nearest = (beat - 0.5).rounded()          // the off-beat closest to now
        let away = beat - 0.5 - nearest
        if abs(away) < 0.25, (Int(nearest) + piece) % 2 == 0 {
            reach += hop * offbeat * pow(cos(2 * .pi * away), 2)
        }
        reach *= manner.size
        return Pose(x: reach * sin(manner.angle), y: reach * cos(manner.angle))
    }

    /// The whole line's tilt in radians, limited so a long line's ends do not
    /// travel further than a short one's.
    static func tilt(beat: Double, halfWidth: Double) -> Double {
        let limit = min(tilt * .pi / 180, atan(0.12 / max(0.1, halfWidth)))
        return -limit * cos(.pi * (beat - waveDelay / 2))
    }

    // The sizes below are what shows at the default strength of 0.6, in em.
    private static let shown = 1 / 0.6
    static let chopUp = 0.16 * shown
    static let chopDown = 0.05 * shown
    static let skaPress = 0.03 * shown
    static let punkHit = 0.11 * shown
    static let punkSquash = 0.07 * shown
    static let holdShrink = 0.07 * shown

    /// 1 from just before the nearest moment between two beats until a little
    /// after: up in 30 ms, there exactly on time, a short hold and down again.
    static func chop(beat: Double, beatsPerSecond: Double) -> (amount: Double, count: Int) {
        guard beatsPerSecond > 0 else { return (0, 0) }
        func smooth(_ x: Double) -> Double { let t = min(1, max(0, x)); return t * t * (3 - 2 * t) }
        // The one under way or coming up: each belongs to the time around it
        let count = (beat - 0.5 + 0.03 * beatsPerSecond).rounded(.down)
        let since = (beat - 0.5 - count) / beatsPerSecond
        let rise = smooth((since + 0.03) / 0.03)
        let fall = smooth((since - 0.14 / beatsPerSecond) / 0.07)
        return (rise * (1 - fall), Int(count))
    }

    /// 1 on the beat, gone well before the next, with a 25 ms approach.
    static func press(beat: Double, beatsPerSecond: Double) -> Double {
        let phase = beat - beat.rounded(.down)
        let approach = max(0, 1 - (1 - phase) / max(0.01, 0.025 * beatsPerSecond))
        return max(exp(-7 * phase), approach)
    }

    /// Ska: the line gives a little on the beat, and between beats the words jump
    /// like a dancer's feet, odd and even in turn. All leave the ground together.
    static func skank(piece: Int, beat: Double, beatsPerSecond: Double, manner: Manner = Manner()) -> Pose {
        let chop = chop(beat: beat, beatsPerSecond: beatsPerSecond)
        let isUp = (chop.count + piece) % 2 == 0
        let reach = chop.amount * (isUp ? chopUp : -chopDown) * manner.size
        let press = skaPress * press(beat: beat, beatsPerSecond: beatsPerSecond) * (1 - chop.amount)
        return Pose(x: reach * sin(manner.angle), y: reach * cos(manner.angle) - press)
    }

    /// How much of the punk hit a tempo deserves: none for a slow song.
    static func drive(beatsPerSecond: Double) -> Double { min(1, max(0, (beatsPerSecond * 60 - 110) / 40)) }

    /// Fast in, dead stop.
    static let arrival = 0.18
    static let arrivalCurve: (Float, Float, Float, Float) = (0.16, 1, 0.3, 1)

    static let repeatStep = 0.15
    static let mostEmphasis = 1.4

    /// A line that came before in the song moves a little more each time.
    static func emphasis(of index: Int, in lines: [String]) -> Double {
        guard lines.indices.contains(index) else { return 1 }
        let line = bare(lines[index])
        guard line.count >= 2 else { return 1 }
        let before = lines[..<index].filter { bare($0) == line }.count
        return min(mostEmphasis, 1 + repeatStep * Double(before))
    }

    /// The same for a word sung several times in a row.
    static func emphasis(words: [String]) -> [Double] {
        var run = 0
        return words.indices.map { i in
            let word = bare(words[i])
            run = i > 0 && !word.isEmpty && word == bare(words[i - 1]) ? run + 1 : 0
            return min(mostEmphasis, 1 + repeatStep * Double(run))
        }
    }

    private static func bare(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static let burstSeconds = 0.6
    static let burstReach = 0.5   // em
    static let burstScale = 0.25

    /// 1 at the hit, then a damped spring back to 0; readable again by 0.25s.
    static func burstEnvelope(_ time: TimeInterval) -> Double {
        guard time >= 0, time < burstSeconds else { return 0 }
        let attack = min(1, time / 0.03)
        let settle = min(1, (burstSeconds - time) / 0.15)
        return attack * settle * exp(-7 * max(0, time - 0.03)) * cos(2 * .pi * 1.6 * max(0, time - 0.03))
    }

    /// A burst on screen. Inside a burst passage each new line gets a smaller one.
    struct Burst: Equatable {
        var time: TimeInterval = 0
        var seed: Int
        var size = 1.0
        var flashes = true

        static func small(seed: Int) -> Burst { Burst(seed: seed, size: 0.5, flashes: false) }
    }
    static let smallestGap: TimeInterval = 1

    /// `offset` is the piece's distance from the line's centre, -1...1.
    static func burst(piece: Int, offset: Double, seed: Int, time: TimeInterval, manner: Manner = Manner()) -> Pose {
        let envelope = burstEnvelope(time)
        guard envelope != 0 else { return Pose() }
        let away = offset == 0 ? 0 : (offset > 0 ? 1.0 : -1.0) * (0.35 + 0.65 * abs(offset))
        // Away from the middle, turned by the word's own angle
        let reach = burstReach * manner.size * envelope
        let x = away, y = 0.35 * random(piece, seed, 1)
        return Pose(x: reach * (x * cos(manner.angle) + y * sin(manner.angle)),
                    y: reach * (y * cos(manner.angle) - x * sin(manner.angle)),
                    scale: 1 + burstScale * envelope,
                    angle: 14 * .pi / 180 * random(piece, seed, 2) * envelope)
    }

    /// -1...1, the same every time for the same inputs.
    static func random(_ a: Int, _ b: Int, _ c: Int) -> Double {
        var hash = UInt64(bitPattern: Int64(a &* 73_856_093 ^ b &* 19_349_663 ^ c &* 83_492_791))
        hash = (hash ^ (hash >> 30)) &* 0xbf58_476d_1ce4_e5b9
        hash = (hash ^ (hash >> 27)) &* 0x94d0_49bb_1331_11eb
        return Double((hash ^ (hash >> 31)) >> 12) / Double(1 << 51) - 1
    }
}

// MARK: - Heavy and light words

extension PulseMotion {
    /// The most any word moves compared with a plain one, all reasons together.
    static let mostSize = 1.5

    /// How much each word weighs, for the size of its movement only. Judged by
    /// script and shape: kanji carry meaning, particles and "of" hardly any.
    /// - Parameter inJapanese: whether the song is, since a line of kanji alone does not tell
    static func weights(words: [String], inJapanese: Bool) -> [Double] {
        let isJapanese = inJapanese || words.contains(where: hasKana)
        func letters(_ word: String) -> String { String(word.filter { $0.isLetter }) }
        func isLatin(_ word: String) -> Bool {
            let letters = letters(word)
            return !letters.isEmpty && letters.unicodeScalars.allSatisfy { $0.value < 0x250 || $0.properties.isDiacritic }
        }
        func isCapitals(_ word: String) -> Bool {
            let letters = letters(word)
            return letters.count >= 2 && letters == letters.uppercased()
        }
        func isHangul(_ word: String) -> Bool { word.unicodeScalars.contains { (0xAC00...0xD7AF).contains($0.value) } }
        func longest(_ isOne: (String) -> Bool, atLeast: Int) -> Int? {
            var best: Int?
            for i in words.indices where isOne(words[i]) && letters(words[i]).count >= atLeast {
                if best == nil || letters(words[i]).count > letters(words[best!]).count { best = i }
            }
            return best
        }
        let longestLatin = longest(isLatin, atLeast: 6)
        let hanguls = words.filter(isHangul).count
        let longestHangul = hanguls > 1 ? longest(isHangul, atLeast: 2) : nil
        // Where everything is in capitals, capitals say nothing
        let capitalsStandOut = words.contains { isLatin($0) && $0.contains(where: \.isLowercase) }

        return words.indices.map { i in
            let word = words[i]
            var weight: Double
            if isLatin(word) {
                let letters = letters(word)
                weight = i == longestLatin || (capitalsStandOut && isCapitals(word)) ? 1.20
                    : letters.count <= 2 && letters == letters.lowercased() ? 0.88 : 1
            } else if isHangul(word) {
                weight = i == longestHangul ? 1.18 : 1
            } else {
                weight = isJapanese ? japanese(word) : chinese(word)
            }
            if word.contains(where: { "!?！？‼⁉".contains($0) }) { weight = max(weight, 1.22) }
            return weight
        }
    }

    static func hasKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3041...0x3096).contains($0.value) || (0x30A1...0x30FA).contains($0.value) }
    }

    /// Each character's weight, averaged over the word.
    private static func japanese(_ word: String) -> Double {
        mean(word) { scalar in
            switch scalar.value {
            case 0x3041...0x3096: return 0.90
            case 0x30A1...0x30FA: return 1.08
            case 0x30FC: return 1
            default: return isHan(scalar) ? 1.18 : 1
            }
        }
    }

    private static func chinese(_ word: String) -> Double {
        let characters = word.unicodeScalars.filter(isHan)
        return mean(word) { scalar in
            guard isHan(scalar) else { return 1 }
            if "啊呢吗嗎吧呀啦哦嘛".unicodeScalars.contains(scalar) { return 0.88 }
            // These are particles only on their own: 觉得, 经过 and 土地 are not
            return characters.count == 1 && "的了着著过過得地".unicodeScalars.contains(scalar) ? 0.88 : 1.1
        }
    }

    private static func isHan(_ scalar: Unicode.Scalar) -> Bool {
        LineFillPacing.isIdeographOrKana(scalar) && scalar.value >= 0x3400 && !(0xAC00...0xD7AF).contains(scalar.value)
    }

    private static func mean(_ word: String, _ weight: (Unicode.Scalar) -> Double) -> Double {
        let scalars = word.unicodeScalars.filter(\.properties.isAlphabetic)
        return scalars.isEmpty ? 1 : scalars.reduce(0) { $0 + weight($1) } / Double(scalars.count)
    }
}

// MARK: - Stamped lines

extension PulseMotion {
    /// In a burst passage a new line is stamped on, word by word.
    struct Stamp: Equatable {
        var time: TimeInterval = 0
        /// From one word to the next.
        var stagger: TimeInterval

        init(words: Int, lasting: TimeInterval) {
            // A line that is soon gone must be readable at once
            let total = lasting < 1.5 ? 0 : min(longestStagger, lasting * 0.1)
            stagger = words > 1 ? min(0.05, total / Double(words - 1)) : 0
        }

        func cost(words: Int) -> TimeInterval { stagger * Double(max(0, words - 1)) + 0.3 }
        func isOver(words: Int) -> Bool { time >= stagger * Double(max(0, words - 1)) + stampSeconds }
    }

    static let longestStagger = 0.24
    static let stampSeconds = 0.45
    static let stampDrop = 0.30    // em
    static let stampScale = 0.18

    /// 1 in the air, 0 landed: a spring of stiffness 480 and damping 26, which
    /// goes through by a tenth and comes back.
    static func stampHeight(_ time: TimeInterval) -> Double {
        guard time > 0 else { return 1 }
        guard time < stampSeconds else { return 0 }
        let decay = 13.0, pace = (480 - decay * decay).squareRoot()
        return exp(-decay * time) * (cos(pace * time) + decay / pace * sin(pace * time))
    }

    static func stampOpacity(_ time: TimeInterval) -> Double { min(1, max(0, time / 0.04)) }
}
