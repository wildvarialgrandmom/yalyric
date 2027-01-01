import Foundation

/// Spots the moment a song explodes. Loudness alone says nothing, since loud
/// music is always loud, so everything is measured against the last few seconds.
/// It would rather miss a burst than invent one.
final class BurstDetector {
    static let cooldown = 6.0
    static let quietAfterReset = 2.0
    static let minimumRise = 4.0       // dB
    static let stopDepth = 12.0        // dB
    static let stopLength = 0.3

    private let stepRate: Double
    private let recent: Int            // steps in "now"
    private let before: Int            // steps in "the last few seconds"
    private var power: [Double] = []
    private var levels: [Double] = []  // dB, smoothed over `recent`
    private var sortedPast: [Double] = []  // all of `levels` but the last `recent`, in order
    private var onsets: [Double] = []
    private var longLevels: [Double] = []  // once every 0.1s for 30s
    private var bandNow: [Double] = []
    private var bandBefore: [Double] = []
    private var elapsed = 0.0
    private var sinceBurst = Double.infinity
    private var stoppedFor = 0.0
    private var soundFor = 0.0
    /// Gaps between drum hits are stops too; a real one is longer than those.
    private var gaps: [(end: Double, length: Double)] = []
    private var sinceStop = Double.infinity

    /// Rise of the latest burst in dB, for the log.
    private(set) var lastRise = 0.0

    init(stepRate: Double) {
        self.stepRate = stepRate
        recent = Int(0.12 * stepRate)
        before = Int(4 * stepRate)
    }

    func reset() {
        power = []; levels = []; sortedPast = []; onsets = []; longLevels = []; bandNow = []; bandBefore = []
        elapsed = 0
        sinceBurst = .infinity
        stoppedFor = 0
        soundFor = 0
        gaps = []
        sinceStop = .infinity
    }

    /// - Parameters:
    ///   - power: mean square of this step's samples
    ///   - onset: how suddenly the whole spectrum rose
    ///   - bands: amplitude per frequency band
    func step(power value: Double, onset: Double, bands: [Float]) -> Bool {
        let dt = 1 / stepRate
        elapsed += dt
        sinceBurst += dt
        sinceStop += dt

        power.append(value)
        if power.count > recent { power.removeFirst() }
        let level = Self.decibels(power.reduce(0, +) / Double(power.count))
        let instant = Self.decibels(power.suffix(3).reduce(0, +) / Double(min(3, power.count)))

        let decibels = bands.map { Self.decibels(Double($0) * Double($0)) }
        if bandNow.isEmpty { bandNow = decibels; bandBefore = decibels }
        for i in decibels.indices {
            bandNow[i] += (decibels[i] - bandNow[i]) * (1 - exp(-dt / 0.04))
            bandBefore[i] += (bandNow[i] - bandBefore[i]) * (1 - exp(-dt / 2))
        }

        defer {
            levels.append(level)
            onsets.append(onset)
            if levels.count > recent {
                let aged = levels[levels.count - 1 - recent]
                sortedPast.insert(aged, at: Self.position(of: aged, in: sortedPast))
            }
            if levels.count > before + recent {
                sortedPast.remove(at: Self.position(of: levels.removeFirst(), in: sortedPast))
                onsets.removeFirst()
            }
            if Int(elapsed * 10) != Int((elapsed - dt) * 10) {
                longLevels.append(level)
                if longLevels.count > 300 { longLevels.removeFirst() }
            }
        }
        guard levels.count > Int(stepRate) else { return false }

        // Near the top, so a kick every other beat still counts as usual
        let usual = sortedPast[Int(Double(sortedPast.count - 1) * 0.97)]
        guard usual > -50 else { return false }  // a song starting is not a burst

        // A sudden stop: remember how long it lasted until the band comes back
        if instant < usual - Self.stopDepth {
            stoppedFor += dt
            let usualGap = gaps.map(\.length).max() ?? 0
            if stoppedFor >= max(Self.stopLength, usualGap * 2) { sinceStop = 0 }
            soundFor = 0
        } else {
            // A lone hi-hat does not end a gap
            soundFor += dt
            if soundFor > 0.05 {
                if stoppedFor > 0 { gaps.append((elapsed, stoppedFor)) }
                stoppedFor = 0
            } else if stoppedFor > 0 {
                stoppedFor += dt
            }
            gaps.removeAll { elapsed - $0.end > 8 }
        }

        guard elapsed > Self.quietAfterReset, sinceBurst > Self.cooldown else { return false }
        // Cheapest first: this runs a hundred times a second
        let wider = zip(bandNow, bandBefore).filter { $0 - $1 >= 3 }.count
        guard wider * 2 >= bands.count else { return false }
        let rise = level - usual
        let comesBack = elapsed > Self.quietAfterReset * 3 && sinceStop < 0.25 && instant > usual - 2
        guard rise >= requiredRise || comesBack else { return false }
        let pastOnsets = onsets.dropLast(recent).sorted()
        let strongest = pastOnsets[Int(Double(pastOnsets.count - 1) * 0.95)]
        let hit = max(onset, onsets.suffix(recent).max() ?? 0)
        guard hit > max(0.02, strongest) else { return false }
        sinceBurst = 0
        sinceStop = .infinity
        lastRise = rise
        return true
    }

    /// Music that swings between quiet and loud anyway has to jump further.
    private var requiredRise: Double {
        guard longLevels.count >= 50 else { return Self.minimumRise }
        let mean = longLevels.reduce(0, +) / Double(longLevels.count)
        let spread = (longLevels.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(longLevels.count)).squareRoot()
        return min(9, Self.minimumRise + max(0, spread - 3) * 0.5)
    }

    /// How close this moment is to a burst, for debugging: level, usual level, rise
    /// needed, share of bands wider, time since a stop.
    var summary: String {
        let usual = sortedPast.isEmpty ? 0 : sortedPast[Int(Double(sortedPast.count - 1) * 0.97)]
        let wider = zip(bandNow, bandBefore).filter { $0 - $1 >= 3 }.count
        return String(format: "%.1f %.1f %.1f %.2f %.2f", levels.last ?? 0, usual, requiredRise,
                      Double(wider) / Double(max(1, bandNow.count)), min(99, sinceStop))
    }

    /// The first index whose value is not less than `value`.
    private static func position(of value: Double, in sorted: [Double]) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] < value { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private static func decibels(_ power: Double) -> Double { 10 * log10(max(power, 1e-9)) }
}
