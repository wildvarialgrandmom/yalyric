import Foundation

/// How far the singer is through the current line, for the overlay's fill.
///
/// Most lyrics only carry a start time per line, so when each line *ends* has to
/// be estimated. Stretching the fill to the next line's start made it crawl
/// through every instrumental break.
public struct LineFill: Equatable {
    /// Seconds since the line started.
    public var elapsed: TimeInterval
    /// Estimated seconds the line is actually sung for.
    public var sungDuration: TimeInterval
    /// Seconds until the next line starts; nil on the last line.
    public var lineDuration: TimeInterval?

    public init(elapsed: TimeInterval, sungDuration: TimeInterval, lineDuration: TimeInterval?) {
        self.elapsed = elapsed
        self.sungDuration = sungDuration
        self.lineDuration = lineDuration
    }

    /// Nothing to sweep: unsynced lyrics, titles and messages show fully lit.
    public static let complete = LineFill(elapsed: 1, sungDuration: 1, lineDuration: nil)

    public var progress: Double { progress(after: 0) }

    /// Progress `delay` seconds from now, assuming playback continues.
    public func progress(after delay: TimeInterval) -> Double {
        guard sungDuration > 0 else { return 1 }
        return min(1, max(0, (elapsed + delay) / sungDuration))
    }

    // MARK: - Interlude

    /// The estimate can run short, so wait a moment before calling it a break.
    static let interludeGrace: TimeInterval = 0.8
    static let minimumInterlude: TimeInterval = 4
    /// The dots clear just before the next line arrives.
    static let interludeTail: TimeInterval = 0.5

    /// 0...1 through the break after this line, or nil while there is none.
    public var interludeProgress: Double? {
        guard let lineDuration else { return nil }
        let start = sungDuration + Self.interludeGrace
        let length = lineDuration - Self.interludeTail - start
        guard length >= Self.minimumInterlude, elapsed >= start, elapsed < start + length else { return nil }
        return (elapsed - start) / length
    }
}

/// Estimates how long a line is sung for from its text and the song's own pace.
enum LineFillPacing {
    /// Used when a song is too short to measure.
    static let defaultSecondsPerUnit: TimeInterval = 0.27
    static let secondsPerUnitRange: ClosedRange<TimeInterval> = 0.08...0.6
    /// A line whose estimate is this close to the next start is treated as sung
    /// straight through, so an estimate slightly off does not finish early.
    static let continuousThreshold = 0.7

    /// Rough syllable count: one per CJK character or kana, one per vowel group
    /// in other words. Punctuation and spaces take no time.
    static func units(in text: String) -> Double {
        var count = 0.0
        var inWord = false, wordHasVowel = false, previousWasVowel = false
        func endWord() {
            if inWord && !wordHasVowel { count += 1 }
            inWord = false; wordHasVowel = false; previousWasVowel = false
        }
        for character in text {
            guard let scalar = character.unicodeScalars.first else { continue }
            if smallKana.contains(scalar) {
                continue  // joins the previous sound
            } else if isSyllabic(scalar) {
                endWord()
                count += 1
            } else if character.isLetter || character.isNumber {
                inWord = true
                let folded = String(character).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                let isVowel = folded.first.map { "aeiouy".contains($0) } ?? false
                if isVowel && !previousWasVowel {
                    count += 1
                    wordHasVowel = true
                }
                previousWasVowel = isVowel
            } else if character != "'" && character != "’" {
                endWord()
            }
        }
        endWord()
        return count
    }

    private static let smallKana = Set("ゃゅょぁぃぅぇぉャュョァィゥェォ".unicodeScalars)

    /// Any character that stands on its own rather than in a word.
    static func isIdeographOrKana(_ scalar: Unicode.Scalar) -> Bool {
        smallKana.contains(scalar) || isSyllabic(scalar)
    }

    /// Han, kana and hangul.
    private static func isSyllabic(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3041...0x3096, 0x30A1...0x30FA, 0x30FC, 0x3400...0x4DBF,
             0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
        default: return false
        }
    }

    /// The song's typical seconds per unit. Gaps only ever make a line look
    /// slower, so this leans on the faster half of the lines.
    static func secondsPerUnit(lines: [LyricLine]) -> TimeInterval {
        var rates: [TimeInterval] = []
        for (line, next) in zip(lines, lines.dropFirst()) {
            let units = Self.units(in: line.text), duration = next.time - line.time
            if units >= 3, duration > 0.3 { rates.append(duration / units) }
        }
        guard rates.count >= 4 else { return defaultSecondsPerUnit }
        rates.sort()
        let rate = rates[Int(Double(rates.count - 1) * 0.4)]
        return min(secondsPerUnitRange.upperBound, max(secondsPerUnitRange.lowerBound, rate))
    }

    static func sungDuration(text: String, lineDuration: TimeInterval, secondsPerUnit: TimeInterval) -> TimeInterval {
        guard lineDuration > 0 else { return 0 }
        let whole = lineDuration * 0.95
        let units = Self.units(in: text)
        // A blank or "♪" line marks a break: nothing is sung, so a long one
        // goes straight to the dots.
        guard units > 0 else { return 0 }
        let estimate = max(0.4, units * secondsPerUnit)
        return estimate >= lineDuration * continuousThreshold ? whole : estimate
    }
}
