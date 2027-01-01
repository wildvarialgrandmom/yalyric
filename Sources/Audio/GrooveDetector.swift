import Foundation
import Accelerate

/// Finds a steady beat in a stream of onset strengths and predicts where the
/// next one falls. Fed one step at a time; knows nothing about audio devices.
final class GrooveDetector {
    static let historySeconds = 6.0
    static let tempoRange = 70.0...220.0
    /// Half and double tempo score almost alike; lean towards this one.
    static let likelyTempo = 150.0
    static let enterConfidence = 0.30
    static let exitConfidence = 0.12
    static let enterAfter = 2.0
    static let exitAfter = 2.0
    /// A song keeps its tempo: one that comes back within this many seconds is
    /// picked up again sooner, and its dotted relatives are taken for it.
    static let memory = 60.0

    private let stepRate: Double
    private let capacity: Int
    private var low: [Float] = []
    private var mid: [Float] = []
    private var stepsSinceEstimate = 0
    private var steadyFor = 0.0
    private var weakFor = 0.0
    private var phaseDisagreements = 0
    private var rivalFor = 0.0
    private var remembered: (period: Double, age: Double)?
    private var phaseErrors: [Double] = []
    /// How far off the predicted beats have been lately, in beats. A wrong tempo
    /// can repeat well, but its beats wander.
    private var wander = 0.25
    private var flips: [Double] = []  // seconds ago
    private var wasBetween = false
    static let steadyWander = 0.10
    static let lostWander = 0.20

    private(set) var isGrooving = false
    /// 0...1, faded in and out.
    private(set) var amount = 0.0
    /// How far the beat stands out from everything else, about 0...1.
    private(set) var confidence = 0.0
    /// Seconds per beat, nil until something periodic turns up.
    private(set) var period: Double?
    /// Counts beats; whole numbers fall on the beat.
    private(set) var beat = 0.0
    /// 0 when the guitars and snare land on the beat, 1 when they land between.
    private(set) var offbeat = 0.0

    var tempo: Double? { period.map { 60 / $0 } }

    /// How far each measured beat fell from the predicted one, in seconds, since
    /// this groove began: median and 95th percentile. Nil before the first.
    var phaseError: (median: Double, worst: Double)? {
        guard !phaseErrors.isEmpty else { return nil }
        let sorted = phaseErrors.sorted()
        return (sorted[sorted.count / 2], sorted[sorted.count * 95 / 100])
    }

    init(stepRate: Double) {
        self.stepRate = stepRate
        capacity = Int(Self.historySeconds * stepRate)
    }

    func step(low lowOnset: Float, mid midOnset: Float) {
        low.append(lowOnset)
        mid.append(midOnset)
        if low.count >= capacity * 2 {
            low.removeFirst(low.count - capacity)
            mid.removeFirst(mid.count - capacity)
        }
        let dt = 1 / stepRate
        if let period { beat += dt / period }
        if let age = remembered?.age { remembered = age < Self.memory ? (remembered!.period, age + dt) : nil }

        stepsSinceEstimate += 1
        if Double(stepsSinceEstimate) >= stepRate * 0.25, Double(low.count) >= stepRate * 3 {
            stepsSinceEstimate = 0
            estimate()
        }
        let goal = isGrooving ? min(1, 0.4 + confidence) : 0
        let time = goal > amount ? 0.8 : 0.6
        amount += (goal - amount) * (1 - exp(-dt / time))
        if !isGrooving, amount < 0.002 { amount = 0 }
    }

    // MARK: - Tempo

    private func estimate() {
        let lows = Self.normalised(low.suffix(capacity))
        let mids = Self.normalised(mid.suffix(capacity))
        let interval = Self.historySeconds / 24
        guard let lows, let mids else {
            settle(confidence: 0, steady: false, interval: interval)
            return
        }
        let count = lows.count
        let both = Self.centred(zip(lows, mids).map { $0 + $1 })

        let shortest = Int(stepRate * 60 / Self.tempoRange.upperBound)
        let longest = Int((stepRate * 60 / Self.tempoRange.lowerBound).rounded(.up))
        let furthest = min(count / 2 + count / 8, longest * 4 + 3)
        guard furthest > longest * 2 else { return }
        // Kicks are compared with kicks and guitars with guitars. Mixed together,
        // a ska upstroke answers the kick and a beat and a half looks periodic.
        // A little of the mix still helps when kick and snare take turns.
        let match = zip(zip(Self.autocorrelation(Self.centred(lows), upTo: furthest),
                            Self.autocorrelation(Self.centred(mids), upTo: furthest)),
                        Self.autocorrelation(both, upTo: furthest)).map { 0.35 * $0.0 + 0.35 * $0.1 + 0.3 * $1 }

        func at(_ lag: Double) -> Double {
            let i = Int(lag)
            guard i >= 0, i + 1 < match.count else { return 0 }
            return match[i] + (match[i + 1] - match[i]) * (lag - Double(i))
        }
        var best = (lag: 0, score: -Double.infinity)
        for lag in shortest...longest {
            let l = Double(lag)
            // The beat itself counts most: at a beat and a half, a fast song repeats
            // weakly, but strongly again at twice that, three beats on
            var score = 0.7 * at(l) + 0.3 * at(2 * l)
            guard score > 0 else { continue }
            let octaves = log2(60 * stepRate / l / Self.likelyTempo)
            score *= exp(-0.5 * pow(octaves / 0.6, 2))
            if let period, abs(l / stepRate / period - 1) < 0.06 { score *= 1.2 }
            if score > best.score { best = (lag, score) }
        }
        let background = max(0, match[shortest...longest].sorted()[(longest - shortest) / 2])
        // The history remembers a beat for seconds after it stops; notice sooner
        let block = Int(stepRate * 1.5)
        let busy = stride(from: count, to: block - 1, by: -block).map { end in
            (end - block..<end).reduce(0) { $0 + Double(lows[$1] + mids[$1]) }
        }
        let share = busy[0] / max(1e-9, busy.max()!)
        let present = min(1, max(0, (share - 0.15) / 0.25))

        /// Later repeats of the beat measure its length more finely.
        func refine(_ start: Double, within reach: Double) -> Double {
            var lag = Self.peak(in: match, near: start, within: reach)
            for multiple in [2.0, 4.0] where lag * multiple + 3 < Double(match.count) {
                let refined = Self.peak(in: match, near: lag * multiple, within: 2)
                if at(refined) > 0.3 * at(lag) { lag = refined / multiple }
            }
            return lag
        }

        if isGrooving, let locked = period {
            // Once locked, ask only whether this beat is still there. Another
            // section may favour half the tempo, or a bar may repeat better than
            // a beat, without the song having changed speed.
            let lag = refine(locked * stepRate, within: max(1.5, locked * stepRate * 0.04))
            let beats = (at(lag) + at(2 * lag)) / 2, bars = (at(2 * lag) + at(4 * lag)) / 2
            let found = max(0, max(beats, bars) - background) * present
            let rival = best.lag > 0 ? (at(Double(best.lag)) + at(2 * Double(best.lag))) / 2 - background : 0
            let octaves = log2(Double(max(1, best.lag)) / lag)
            let related = abs(octaves - octaves.rounded()) < 0.06
            rivalFor = !related && rival > max(0.3, found * 1.5) ? rivalFor + interval : 0
            if abs(lag / stepRate / locked - 1) < 0.04 { period = locked + (lag / stepRate - locked) * 0.3 }
            settle(confidence: rivalFor > 1.5 || wander > Self.lostWander ? 0 : found, steady: true, interval: present < 0.5 ? interval * 2 : interval)
            followPhase(lows: lows, mids: mids)
            return
        }

        guard best.lag > 0 else {
            settle(confidence: 0, steady: false, interval: interval)
            return
        }
        var lag = refine(Double(best.lag), within: 1.5)
        // The beat from a moment ago, or half or double it, is that beat again
        var isReturning = false
        if let old = remembered?.period {
            let ratio = lag / stepRate / old
            if let related = [1, 2, 0.5, 1.5, 2.0 / 3, 0.75, 4.0 / 3].first(where: { abs(ratio / $0 - 1) < 0.035 }) {
                isReturning = true
                lag /= related
            }
        }
        let found = max(0, (at(lag) + at(2 * lag)) / 2 - background) * present
        let measured = lag / stepRate
        let steady = period.map { abs(measured / $0 - 1) < 0.04 } ?? false
        period = steady ? period! + (measured - period!) * 0.3 : measured
        settle(confidence: found, steady: steady, interval: interval, isReturning: isReturning)
        followPhase(lows: lows, mids: mids)
    }

    private func settle(confidence found: Double, steady: Bool, interval: Double, isReturning: Bool = false) {
        confidence += (found - confidence) * 0.5
        if isGrooving {
            weakFor = confidence < Self.exitConfidence ? weakFor + interval : 0
            if weakFor >= Self.exitAfter {
                isGrooving = false
                steadyFor = 0
                remembered = period.map { ($0, 0) }
            }
        } else {
            steadyFor = confidence >= Self.enterConfidence && steady && wander < Self.steadyWander ? steadyFor + interval : 0
            if steadyFor >= (isReturning ? 0.75 : Self.enterAfter) {
                isGrooving = true
                weakFor = 0
                rivalFor = 0
                phaseErrors = []
            }
        }
    }

    // MARK: - Phase

    private func followPhase(lows: [Float], mids: [Float]) {
        guard let period else { return }
        let lag = period * stepRate
        let last = lows.count - 1
        func strength(_ values: [Float], back: Double) -> Double {
            let position = Double(last) - back
            guard position >= 0 else { return 0 }
            let i = Int(position), fraction = position - Double(i)
            return Double(values[i]) * (1 - fraction) + Double(values[min(last, i + 1)]) * fraction
        }
        /// How strongly `values` hit at this distance before now, over recent beats.
        func comb(_ values: [Float], _ offset: Double) -> Double {
            var sum = 0.0, weight = 1.0, back = offset
            while back <= Double(last) {
                sum += strength(values, back: back) * weight
                weight *= 0.9
                back += lag
            }
            return sum
        }
        // Kick and bass mark the beat; the rest only breaks ties
        let scores = (0..<max(2, Int(lag))).map { comb(lows, Double($0)) + 0.35 * comb(mids, Double($0)) }
        let top = scores.indices.max { scores[$0] < scores[$1] }!
        let before = scores[(top + scores.count - 1) % scores.count], after = scores[(top + 1) % scores.count]
        let curve = before - 2 * scores[top] + after
        let offset = Double(top) + (curve < 0 ? 0.5 * (before - after) / curve : 0)

        var error = offset / lag - beat.truncatingRemainder(dividingBy: 1)
        error -= error.rounded()
        // Exactly half a beat out is the accent moving to the off-beat, as punk
        // drummers do all the time; anything else is being lost
        wander += ((abs(error) > 0.42 ? 0.08 : abs(error)) - wander) * 0.25
        if changesSides(error, period: period) { return }
        if isGrooving { phaseErrors.append(abs(error) * period) }
        if !isGrooving {
            beat += error
            phaseDisagreements = 0
        } else if abs(error) < 0.25 {
            beat += error * 0.25
            phaseDisagreements = 0
        } else {
            // Half a beat out: a fill, or a real mistake. Wait and see.
            phaseDisagreements += 1
            if phaseDisagreements >= 8 { beat += error * 0.25 }
        }

        func hit(_ centre: Double) -> Double {
            [-2.0, -1, 0, 1, 2].map { shift in
                comb(mids, (centre + shift + lag).truncatingRemainder(dividingBy: lag))
            }.max()!
        }
        let on = hit(offset), off = hit(offset + lag / 2)
        let share = on + off > 0 ? off / (on + off) : 0
        let found = min(1, max(0, (share - 0.55) / 0.25))
        offbeat += (found - offbeat) * 0.3
    }

    /// The strong beat landing now on a beat, now exactly between two, again and
    /// again: the real beat is twice as fast.
    /// - Returns: whether the locked beat was just replaced by that one.
    private func changesSides(_ error: Double, period: Double) -> Bool {
        let interval = Self.historySeconds / 24
        flips = flips.map { $0 + interval }.filter { $0 < 5 }
        let isBetween = abs(error) > 0.42
        // While locked the count stays put, so a flip is a change of sides;
        // before that the count follows at once, so every miss is one
        if isGrooving ? isBetween != wasBetween : isBetween { flips.append(0) }
        wasBetween = isBetween
        guard flips.count >= 3, 120 / period <= Self.tempoRange.upperBound else { return false }
        flips = []
        if isGrooving {
            self.period = period / 2
            beat *= 2
            wander = 0
            phaseDisagreements = 0
        } else {
            remembered = (period / 2, 0)
        }
        return isGrooving
    }

    // MARK: - Helpers

    /// Unit-variance copy, or nil when nothing happens.
    private static func normalised(_ values: ArraySlice<Float>) -> [Float]? {
        let array = Array(values)
        var mean: Float = 0, square: Float = 0
        vDSP_meanv(array, 1, &mean, vDSP_Length(array.count))
        vDSP_measqv(array, 1, &square, vDSP_Length(array.count))
        let deviation = max(0, square - mean * mean).squareRoot()
        guard deviation > 1e-4 else { return nil }
        // A little blur, so beats a few milliseconds apart still line up
        return array.indices.map { i in
            (0.25 * array[max(0, i - 1)] + 0.5 * array[i] + 0.25 * array[min(array.count - 1, i + 1)]) / deviation
        }
    }

    private static func centred(_ values: [Float]) -> [Float] {
        let mean = values.reduce(0, +) / Float(max(1, values.count))
        return values.map { $0 - mean }
    }

    private static func autocorrelation(_ values: [Float], upTo furthest: Int) -> [Double] {
        let count = values.count
        return values.withUnsafeBufferPointer { buffer in
            var result = [Double](repeating: 0, count: furthest)
            for lag in 0..<furthest {
                var sum: Float = 0
                vDSP_dotpr(buffer.baseAddress!, 1, buffer.baseAddress! + lag, 1, &sum, vDSP_Length(count - lag))
                result[lag] = Double(sum) / Double(count - lag)
            }
            let power = max(result[0], 1e-9)
            return result.map { $0 / power }
        }
    }

    private static func peak(in values: [Double], near centre: Double, within reach: Double) -> Double {
        let low = max(1, Int((centre - reach).rounded())), high = min(values.count - 2, Int((centre + reach).rounded()))
        guard low <= high else { return centre }
        let top = (low...high).max { values[$0] < values[$1] }!
        let curve = values[top - 1] - 2 * values[top] + values[top + 1]
        guard curve < 0 else { return Double(top) }
        return Double(top) + min(0.5, max(-0.5, 0.5 * (values[top - 1] - values[top + 1]) / curve))
    }
}
