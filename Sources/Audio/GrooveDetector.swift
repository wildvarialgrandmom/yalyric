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

    /// What the band is playing over the beat.
    enum Feel { case unsure, ska, straight }
    static let skaEnter = 0.55
    static let skaExit = 0.30
    /// How much of the guitar band's hits must fall between the beats.
    static let chopShare = 0.55...0.75
    /// Chops must be at least this strong next to the loudest hit on a beat...
    static let chopPresence = 0.15
    /// ...and not come with a snare's body, as in double-time punk.
    static let snareShare = 0.40...0.60
    static let straightAfter = 1.5

    private let stepRate: Double
    private let capacity: Int
    private var chops: [Float] = []
    private var bodies: [Float] = []
    private var straightFor = 0.0
    private var feel = Feel.unsure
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
    /// A tempo that repeats well but whose beats never settle, set aside for a while.
    private var rejected: (period: Double, age: Double)?
    private var unsettledFor = 0.0
    private var halvedFor = 0.0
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
    /// 0...1 each, changing over at a beat; what is left of 1 is "unsure".
    private(set) var ska = 0.0
    private(set) var straight = 0.0
    private var settledFeel = Feel.unsure
    /// 0 when the guitars play on the beat or straight through, 1 when they
    /// play between the beats.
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

    /// - Parameters:
    ///   - chopOnset: the guitar band; nil when it was not measured apart
    ///   - bodyOnset: the snare's low end
    func step(low lowOnset: Float, mid midOnset: Float, chop chopOnset: Float? = nil, body bodyOnset: Float = 0) {
        low.append(lowOnset)
        mid.append(midOnset)
        chops.append(chopOnset ?? midOnset)
        bodies.append(bodyOnset)
        if low.count >= capacity * 2 {
            low.removeFirst(low.count - capacity)
            mid.removeFirst(mid.count - capacity)
            chops.removeFirst(chops.count - capacity)
            bodies.removeFirst(bodies.count - capacity)
        }
        let dt = 1 / stepRate
        let beatBefore = beat
        if let period { beat += dt / period }
        if beat.rounded(.down) != beatBefore.rounded(.down) || !isGrooving { settledFeel = isGrooving ? feel : .unsure }
        ska += ((settledFeel == .ska ? 1 : 0) - ska) * (1 - exp(-dt / 0.12))
        straight += ((settledFeel == .straight ? 1 : 0) - straight) * (1 - exp(-dt / 0.12))
        if let age = rejected?.age { rejected = age < 10 ? (rejected!.period, age + dt) : nil }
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
            if let rejected, abs(l / stepRate / rejected.period - 1) < 0.05 { score *= 0.4 }
            else if let period, abs(l / stepRate / period - 1) < 0.06 { score *= 1.2 }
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
            unsettledFor = confidence >= Self.enterConfidence && steady && wander >= Self.steadyWander ? unsettledFor + interval
                : steadyFor > 1 ? 0 : unsettledFor
            if unsettledFor >= 2, let period {
                rejected = (period, 0)
                unsettledFor = 0
            }
            steadyFor = confidence >= Self.enterConfidence && steady && wander < Self.steadyWander ? steadyFor + interval : 0
            if steadyFor >= (isReturning ? 0.75 : Self.enterAfter) {
                isGrooving = true
                weakFor = 0
                rivalFor = 0
                unsettledFor = 0
                halvedFor = 0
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

        // Chops at a quarter and three quarters of the beat, none halfway: this
        // is ska at twice the tempo
        let isHalved = isGrooving && 120 / period <= 210
            && measureOffbeat(offset: offset, lag: lag / 2) > 0.7
        halvedFor = isHalved ? halvedFor + Self.historySeconds / 24 : 0
        if halvedFor >= 2 {
            halvedFor = 0
            self.period = period / 2
            beat *= 2
            return
        }
        offbeat += (measureOffbeat(offset: offset, lag: lag) - offbeat) * 0.3
        decideFeel()
    }

    /// A ska guitar plays between every two beats. Kick and snare are louder but
    /// take turns on the beats, so the chops are compared with the *weaker* of
    /// two neighbouring beats. Straight eighths are as strong there as between.
    private func measureOffbeat(offset: Double, lag: Double) -> Double {
        let bar = lag * 2  // two beats
        /// Hits at two places a beat apart, above what goes on all the time.
        func hits(_ values: [Float], at place: Double) -> (weak: Double, strong: Double, usual: Double) {
            func comb(_ start: Double) -> Double {
                var sum = 0.0, weight = 1.0, total = 0.0
                var back = start.truncatingRemainder(dividingBy: bar)
                if back < 0 { back += bar }
                while Int(back) + 1 < values.count {
                    let i = values.count - 1 - Int(back), fraction = back - back.rounded(.down)
                    sum += (Double(values[i]) * (1 - fraction) + Double(values[i - 1]) * fraction) * weight
                    total += weight
                    weight *= 0.81
                    back += bar
                }
                return sum / max(total, 1e-9)
            }
            let usual = (0..<Int(bar)).reduce(0) { $0 + comb(Double($1)) } / Double(Int(bar))
            func near(_ centre: Double) -> Double { max(0, [-2.0, -1, 0, 1, 2].map { comb(centre + $0) }.max()! - usual) }
            let one = near(place), other = near(place + lag)
            return (min(one, other), max(one, other), usual)
        }
        let guitars = Array(chops.suffix(capacity)), snares = Array(bodies.suffix(capacity))
        let on = hits(guitars, at: offset), off = hits(guitars, at: offset + lag / 2)
        guard off.weak > Self.chopPresence * on.strong, off.weak > 0.5 * off.usual, off.weak > 1e-6 else { return 0 }
        let found = Self.ramp(off.weak / (off.weak + on.weak), Self.chopShare)
        let bodyOn = hits(snares, at: offset).strong, bodyOff = hits(snares, at: offset + lag / 2).weak
        let snare = bodyOn + bodyOff > 1e-6 ? bodyOff / (bodyOn + bodyOff) : 0
        return found * (1 - Self.ramp(snare, Self.snareShare))
    }

    private func decideFeel() {
        let interval = Self.historySeconds / 24
        let isPlain = isGrooving && confidence >= Self.enterConfidence * 0.8 && offbeat < Self.skaExit
        straightFor = isPlain ? straightFor + interval : 0
        switch feel {
        case _ where !isGrooving: feel = .unsure
        case .ska: if offbeat < Self.skaExit { feel = .unsure }
        case .unsure, .straight:
            if offbeat > Self.skaEnter { feel = .ska }
            else if straightFor >= Self.straightAfter { feel = .straight }
            else if confidence < Self.exitConfidence { feel = .unsure }
        }
    }

    private static func ramp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(1, max(0, (value - range.lowerBound) / (range.upperBound - range.lowerBound)))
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
