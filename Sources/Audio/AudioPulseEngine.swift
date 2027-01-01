import Foundation

/// Everything the visuals need, computed from a stream of samples in fixed
/// steps, so the result does not depend on how often the screen refreshes.
final class AudioPulseEngine {
    static let stepSeconds = 0.01
    /// Seconds the excitement of a burst lasts.
    static let burstAfterglow = 4.0

    enum Event {
        case groove(tempo: Double, offbeat: Double)
        case grooveEnded(offbeat: Double, phaseError: (median: Double, worst: Double)?)
        case burst(rise: Double)
    }

    private(set) var frame = AudioPulseFrame.silent
    private(set) var groove: GrooveDetector
    private var bursts: BurstDetector
    private let analyzer = AudioPulseAnalyzer()
    private let sampleRate: Double
    private let hop: Int
    private var pending: [Float] = []
    private var window = [Float](repeating: 0, count: AudioPulseAnalyzer.fftSize)
    private var lowMean: Float = 0
    private var midMean: Float = 0
    private var chopMean: Float = 0
    private var bodyMean: Float = 0
    private var sinceBurst = Double.infinity
    private var burstCount = 0
    private var events: [Event] = []
    /// Called after every step with a few numbers, when someone is debugging.
    var trace: ((String) -> Void)?

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        hop = max(64, Int(sampleRate * Self.stepSeconds))
        groove = GrooveDetector(stepRate: sampleRate / Double(hop))
        bursts = BurstDetector(stepRate: sampleRate / Double(hop))
    }

    /// Forgets the beat and holds bursts back: the music jumped.
    func restart() {
        groove = GrooveDetector(stepRate: sampleRate / Double(hop))
        bursts.reset()
        sinceBurst = .infinity
        pending = []
    }

    func feed(_ samples: [Float]) {
        pending += samples
        var used = 0
        while pending.count - used >= hop {
            window.removeFirst(hop)
            window += pending[used..<(used + hop)]
            used += hop
            step(window)
        }
        pending.removeFirst(used)
    }

    /// Time passing with no sound arriving.
    func idle(_ seconds: TimeInterval) {
        for _ in 0..<min(20, Int((seconds / Self.stepSeconds).rounded(.up))) { step(nil) }
    }

    func takeEvents() -> [Event] {
        defer { events = [] }
        return events
    }

    private func step(_ samples: [Float]?) {
        let dt = Double(hop) / sampleRate
        let previous = frame
        var next = analyzer.process(samples, sampleRate: sampleRate, dt: dt)

        let onset = samples == nil ? (low: 0, mid: 0, all: 0) : analyzer.onset
        lowMean += (onset.low - lowMean) * Float(1 - exp(-dt / 0.3))
        midMean += (onset.mid - midMean) * Float(1 - exp(-dt / 0.3))
        chopMean += (analyzer.chop - chopMean) * Float(1 - exp(-dt / 0.3))
        bodyMean += (analyzer.body - bodyMean) * Float(1 - exp(-dt / 0.3))
        let wasGrooving = groove.isGrooving
        groove.step(low: max(0, onset.low - lowMean), mid: max(0, onset.mid - midMean),
                    chop: max(0, analyzer.chop - chopMean), body: max(0, analyzer.body - bodyMean))
        if groove.isGrooving != wasGrooving {
            events.append(groove.isGrooving ? .groove(tempo: groove.tempo ?? 0, offbeat: groove.offbeat) : .grooveEnded(offbeat: groove.offbeat, phaseError: groove.phaseError))
        }

        sinceBurst += dt
        if let samples {
            let latest = samples.suffix(hop)
            let power = latest.reduce(0) { $0 + Double($1) * Double($1) } / Double(hop)
            if bursts.step(power: power, onset: Double(onset.all), bands: analyzer.amplitudes) {
                burstCount += 1
                sinceBurst = 0
                events.append(.burst(rise: bursts.lastRise))
            }
        }

        if let trace {
            trace(String(format: "%.4f %.4f %.4f %.3f %.1f %d ", onset.low, onset.mid, onset.all,
                         groove.confidence, groove.tempo ?? 0, groove.isGrooving ? 1 : 0) + bursts.summary
                  + String(format: " %.4f %.4f", analyzer.chop, analyzer.body))
        }

        // The glow follows loudness slowly: at 180 BPM the raw level would flicker
        let time = next.energy > previous.glow ? 0.25 : 0.6
        next.glow = previous.glow + (next.energy - previous.glow) * Float(1 - exp(-dt / time))
        next.groove = groove.amount
        next.beat = groove.beat
        next.beatsPerSecond = groove.period.map { 1 / $0 } ?? 0
        next.offbeat = groove.offbeat
        next.ska = groove.ska
        next.straight = groove.straight
        next.isExploding = bursts.isExploding
        next.accentCount = bursts.accents
        next.isHeld = samples != nil && bursts.isStopped && groove.amount > 0.3
        next.excitement = bursts.isExploding ? 1 : sinceBurst > Self.burstAfterglow + 1 ? 0
            : min(1, max(0, Self.burstAfterglow + 1 - sinceBurst))
        next.burstCount = burstCount
        frame = next
    }
}

/// Turns the engine's beat, which arrives in lumps whenever Core Audio delivers
/// a buffer, into one that glides with the display.
struct BeatClock {
    private(set) var beat = 0.0

    mutating func advance(to frame: AudioPulseFrame, lead: TimeInterval, dt: TimeInterval) {
        let target = frame.beat + lead * frame.beatsPerSecond
        beat += dt * frame.beatsPerSecond
        let error = target - beat
        beat = frame.groove < 0.01 || abs(error) > 2 ? target : beat + error * min(1, dt * 6)
    }
}
