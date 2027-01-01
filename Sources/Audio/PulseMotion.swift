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
