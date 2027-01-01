import Foundation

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

    /// Where the text may be cut, as UTF-16 offsets of each piece's start: one
    /// piece per Han, kana or hangul character and per emoji, one per word
    /// otherwise. Spaces and punctuation stay with the piece before them.
    static func pieceStarts(in text: String) -> [Int] {
        var starts: [Int] = []
        var inWord = false
        var offset = 0
        for character in text {
            let scalar = character.unicodeScalars.first!
            if LineFillPacing.isIdeographOrKana(scalar) || scalar.properties.isEmojiPresentation {
                starts.append(offset)
                inWord = false
            } else if character.isLetter || character.isNumber {
                if !inWord { starts.append(offset) }
                inWord = true
            } else if character != "'" && character != "’" && character != "-" {
                inWord = false
            }
            offset += character.utf16.count
        }
        if !text.isEmpty {
            if starts.isEmpty { starts = [0] } else { starts[0] = 0 }
        }
        return starts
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

    static let sway = 0.12        // em
    static let tilt = 1.2         // degrees
    static let hop = 0.14         // em
    /// How far the wave trails from the first piece to the last, in beats.
    static let waveDelay = 0.35

    /// Side to side once every two beats, each piece a little after the one
    /// before it. When the accents fall between beats, odd and even pieces take
    /// turns hopping on them, like skanking.
    static func groove(piece: Int, of count: Int, beat: Double, offbeat: Double) -> Pose {
        let along = count > 1 ? Double(piece) / Double(count - 1) : 0
        let x = sway * cos(.pi * (beat - waveDelay * along))
        let nearest = (beat - 0.5).rounded()          // the off-beat closest to now
        let away = beat - 0.5 - nearest
        var y = 0.0
        if abs(away) < 0.25, (Int(nearest) + piece) % 2 == 0 {
            y = hop * offbeat * pow(cos(2 * .pi * away), 2)
        }
        return Pose(x: x, y: y)
    }

    /// The whole line's tilt in radians, limited so a long line's ends do not
    /// travel further than a short one's.
    static func tilt(beat: Double, halfWidth: Double) -> Double {
        let limit = min(tilt * .pi / 180, atan(0.12 / max(0.1, halfWidth)))
        return -limit * cos(.pi * (beat - waveDelay / 2))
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

    /// `offset` is the piece's distance from the line's centre, -1...1.
    static func burst(piece: Int, offset: Double, seed: Int, time: TimeInterval) -> Pose {
        let envelope = burstEnvelope(time)
        guard envelope != 0 else { return Pose() }
        let away = offset == 0 ? 0 : (offset > 0 ? 1.0 : -1.0) * (0.35 + 0.65 * abs(offset))
        return Pose(x: burstReach * away * envelope,
                    y: burstReach * 0.35 * random(piece, seed, 1) * envelope,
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
