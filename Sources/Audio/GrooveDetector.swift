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
    static let exitConfidence = 0.18
    static let enterAfter = 2.0
    static let exitAfter = 1.5

    private let stepRate: Double
    private let capacity: Int
    private var low: [Float] = []
    private var mid: [Float] = []
    private var stepsSinceEstimate = 0
    private var steadyFor = 0.0
    private var weakFor = 0.0
    private var phaseDisagreements = 0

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
            var score = (at(l) + at(2 * l)) / 2
            guard score > 0 else { continue }
            let octaves = log2(60 * stepRate / l / Self.likelyTempo)
            score *= exp(-0.5 * pow(octaves / 0.6, 2))
            if let period, abs(l / stepRate / period - 1) < 0.06 { score *= 1.2 }
            if score > best.score { best = (lag, score) }
        }
        guard best.lag > 0 else {
            settle(confidence: 0, steady: false, interval: interval)
            return
        }

        // Later repeats of the beat measure its length more finely
        var lag = Self.peak(in: match, near: Double(best.lag), within: 1.5)
        for multiple in [2.0, 4.0] where lag * multiple + 3 < Double(match.count) {
            let refined = Self.peak(in: match, near: lag * multiple, within: 2)
            if at(refined) > 0.3 * at(lag) { lag = refined / multiple }
        }
        let background = match[shortest...longest].sorted()[(longest - shortest) / 2]
        // The history remembers a beat for seconds after it stops; notice sooner
        let block = Int(stepRate * 1.5)
        let busy = stride(from: count, to: block - 1, by: -block).map { end in
            (end - block..<end).reduce(0) { $0 + Double(lows[$1] + mids[$1]) }
        }
        let share = busy[0] / max(1e-9, busy.max()!)
        let found = max(0, (at(lag) + at(2 * lag)) / 2 - max(0, background)) * min(1, max(0, (share - 0.15) / 0.25))

        let measured = lag / stepRate
        let steady = period.map { abs(measured / $0 - 1) < 0.04 } ?? false
        if !isGrooving || steady {
            period = steady ? period! + (measured - period!) * 0.3 : measured
        }
        settle(confidence: isGrooving && !steady ? found * 0.5 : found, steady: steady, interval: interval)
        followPhase(lows: lows, mids: mids)
    }

    private func settle(confidence found: Double, steady: Bool, interval: Double) {
        confidence += (found - confidence) * 0.5
        if isGrooving {
            weakFor = confidence < Self.exitConfidence ? weakFor + interval : 0
            if weakFor >= Self.exitAfter { isGrooving = false; steadyFor = 0 }
        } else {
            steadyFor = confidence >= Self.enterConfidence && steady ? steadyFor + interval : 0
            if steadyFor >= Self.enterAfter { isGrooving = true; weakFor = 0 }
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
