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
    /// The band dropping out: this much quieter than the song's loud parts...
    static let breakDepth = 6.0        // dB
    /// ...for at least this long. Loud records are squeezed so flat that coming
    /// back from a break is the only jump they have.
    static let breakLength = 1.2
    /// The whole band stopping short and hitting together: a dip this deep and
    /// gone again within a quarter of a second. Drums alone leave dips too, so
    /// it must also be half as deep again as the song's own of late.
    static let stabDepth = 9.0         // dB
    /// Where the song has hardly any dips, two of these a bar apart will do.
    static let barStabDepth = 6.0
    static let anyStab = 4.5
    /// A passage goes on while the spectrum keeps opening up like this.
    static let openEnough = 0.45
    static let passageFade = 1.0
    static let longestPassage = 15.0

    /// A stop is worth holding still for after this long, but not for ever; and
    /// below this level it is a pause or the end rather than a band's stop.
    static let holdAfter = 0.08
    static let longestHold = 2.0
    static let holdFloor = -65.0       // dB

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
    private var lastLoud = -Double.infinity
    private var isSudden = false

    /// Whether the band has just stopped dead and may come back any moment.
    private(set) var isStopped = false
    /// Gaps between drum hits are stops too; a real one is longer than those.
    private var gaps: [(end: Double, length: Double)] = []
    private var sinceStop = Double.infinity
    /// How loud this song's loud parts are, from the last 30 seconds.
    private var loud = -90.0
    private var openness = 0.0
    private var closedFor = 0.0
    private var stabs: [(time: Double, depth: Double, isLoud: Bool)] = []

    /// Counts the band's hits inside a passage, after the one that opened it.
    private(set) var accents = 0

    /// Whether the song is still in the passage its last burst opened.
    private(set) var isExploding = false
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
        lastLoud = -.infinity
        isStopped = false
        gaps = []
        sinceStop = .infinity
        loud = -90
        openness = 0
        closedFor = 0
        stabs = []
        isExploding = false
    }

    /// - Parameters:
    ///   - power: mean square of this step's samples
    ///   - onset: how suddenly the whole spectrum rose
    ///   - bands: amplitude per frequency band
    func step(power value: Double, onset: Double, bands: [Float]) -> Bool {
        let dt = 1 / stepRate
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

        let wider = Double(zip(bandNow, bandBefore).filter { $0 - $1 >= 3 }.count) / Double(max(1, bands.count))
        return step(level: level, instant: instant, onset: onset, wider: wider)
    }

    /// The decision itself, from loudness in dB, onset and the share of bands
    /// that are clearly louder than over the last seconds.
    func step(level: Double, instant: Double, onset: Double, wider: Double) -> Bool {
        let dt = 1 / stepRate
        elapsed += dt
        sinceBurst += dt
        sinceStop += dt
        openness += (wider - openness) * (1 - exp(-dt / 0.7))
        if isExploding {
            closedFor = openness < Self.openEnough ? closedFor + dt : 0
            if closedFor >= Self.passageFade || sinceBurst >= Self.longestPassage { isExploding = false }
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
                loud = longLevels.sorted()[Int(Double(longLevels.count - 1) * 0.9)]
            }
        }
        isStopped = false
        guard levels.count > Int(stepRate) else { return false }

        // Near the top, so a kick every other beat still counts as usual
        let usual = sortedPast[Int(Double(sortedPast.count - 1) * 0.97)]
        guard usual > -50 else { return false }  // a song starting is not a burst

        // A sudden stop: remember how long it lasted until the band comes back
        if instant > usual - 5 { lastLoud = elapsed }
        if instant < usual - Self.stopDepth {
            // A fade-out takes its time getting here
            if stoppedFor == 0 { isSudden = elapsed - lastLoud < 0.2 }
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

        // Gaps between drum hits are no stops
        let ordinaryGap = gaps.map(\.length).max() ?? 0
        isStopped = isSudden && elapsed > Self.quietAfterReset && instant > Self.holdFloor
            && stoppedFor >= max(Self.holdAfter, ordinaryGap * 1.3) && stoppedFor < Self.longestHold

        let isNewStab = noteStab(level: level, usual: usual)
        let sincePrevious = stabs.count > 1 ? elapsed - stabs[stabs.count - 2].time : .infinity
        // Dips on every beat are just drums
        if isExploding, isNewStab, sinceBurst > 0.5, sincePrevious > 1.2 {
            accents += 1
            openness = max(openness, 0.8)
        }

        guard elapsed > Self.quietAfterReset, sinceBurst > Self.cooldown, !isExploding else { return false }
        if stabOpensPassage(wider: wider) {
            open(rise: level - usual)
            return true
        }
        // Cheapest first: this runs a hundred times a second
        guard wider >= 0.5 else { return false }
        let rise = level - usual
        let comesBack = elapsed > Self.quietAfterReset * 3 && sinceStop < 0.25 && instant > usual - 2
        guard rise >= requiredRise || comesBack || endsBreak(level) else { return false }
        let pastOnsets = onsets.dropLast(recent).sorted()
        let strongest = pastOnsets[Int(Double(pastOnsets.count - 1) * 0.95)]
        let hit = max(onset, onsets.suffix(recent).max() ?? 0)
        guard hit > max(0.02, strongest) else { return false }
        open(rise: rise)
        return true
    }

    private func open(rise: Double) {
        sinceBurst = 0
        sinceStop = .infinity
        lastRise = rise
        isExploding = true
        openness = 1
        closedFor = 0
    }

    /// Remembers every dip that the music comes straight back from.
    /// Dips that only a weaker hit follows count as the song's ordinary ones.
    /// - Returns: whether the music is fully back from a new one
    private func noteStab(level: Double, usual: Double) -> Bool {
        let depth = level - (levels.suffix(Int(0.25 * stepRate)).min() ?? level)
        guard depth >= Self.anyStab, level > usual - 8 else { return false }
        let isLoud = level > usual - 1.5
        if let last = stabs.last, elapsed - last.time < 0.4 {
            let turnsLoud = isLoud && !last.isLoud
            stabs[stabs.count - 1] = (turnsLoud ? elapsed : last.time, max(last.depth, depth), last.isLoud || isLoud)
            return turnsLoud
        }
        stabs.append((elapsed, depth, isLoud))
        stabs.removeAll { elapsed - $0.time > 6 }
        return isLoud
    }

    private func stabOpensPassage(wider: Double) -> Bool {
        // The spectrum takes a moment to show that it is the whole band
        guard let stab = stabs.last, stab.isLoud, elapsed - stab.time < 0.2, elapsed > Self.quietAfterReset * 3.5 else { return false }
        let earlier = stabs.dropLast()
        let depths = earlier.map(\.depth).sorted()
        let ordinary = depths.count >= 4 ? depths[Int(Double(depths.count) * 0.9)] : Self.anyStab
        if wider >= 0.45, stab.depth >= max(Self.stabDepth, ordinary * 1.5) { return true }
        guard let bar = earlier.last, earlier.filter({ stab.time - $0.time < 5 }).count == 1 else { return false }
        return wider >= 0.35 && stab.depth >= Self.barStabDepth && (0.9...2.2).contains(stab.time - bar.time)
    }

    /// Everything was quiet for a while and the whole band is back at once.
    private func endsBreak(_ level: Double) -> Bool {
        let length = Int(Self.breakLength * stepRate), ramp = recent + Int(0.1 * stepRate)
        guard elapsed > Self.quietAfterReset * 3, level > loud - 2, levels.count > length + ramp else { return false }
        let quiet = levels.dropLast(ramp).suffix(length).sorted()
        return quiet[Int(Double(quiet.count - 1) * 0.9)] < loud - Self.breakDepth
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
        let wider = Double(zip(bandNow, bandBefore).filter { $0 - $1 >= 3 }.count) / Double(max(1, bandNow.count))
        return String(format: "%.1f %.1f %.1f %.2f %.2f", levels.last ?? 0, usual, requiredRise, wider, min(99, sinceStop))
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
