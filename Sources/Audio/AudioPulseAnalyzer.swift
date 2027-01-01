import Foundation
import Accelerate

/// What the music is doing right now. Every value is 0...1 relative to the
/// song's own recent loudness.
struct AudioPulseFrame: Equatable {
    /// Log-spaced from `AudioPulseAnalyzer.bandRange`, low to high.
    var bands: [Float]
    var bass: Float
    var energy: Float
    /// Loudness, smoothed enough to light something without flicker.
    var glow: Float = 0

    /// How surely the song is grooving, faded in and out.
    var groove: Double = 0
    /// Counts beats; whole numbers fall on the beat.
    var beat: Double = 0
    var beatsPerSecond: Double = 0
    /// 1 when the accents fall between the beats, as in ska.
    var offbeat: Double = 0
    /// 1 right after a burst, fading over a few seconds.
    var excitement: Double = 0
    /// How surely the guitars chop between the beats, or the band drives
    /// straight ahead: 0...1 each, never both at once.
    var ska = 0.0
    var straight = 0.0
    /// The band has stopped dead in the middle of a groove.
    var isHeld = false
    /// The song is in a passage that stays explosive, not just one hit.
    var isExploding = false
    /// Goes up by one when the whole band hits again inside that passage.
    var accentCount = 0
    /// Goes up by one with every burst.
    var burstCount = 0

    static let silent = AudioPulseFrame(
        bands: [Float](repeating: 0, count: AudioPulseAnalyzer.bandCount), bass: 0, energy: 0)

    var isSilent: Bool {
        bass < 0.002 && energy < 0.002 && glow < 0.002 && groove < 0.002 && !bands.contains { $0 >= 0.002 }
    }
}

/// Turns raw samples into an `AudioPulseFrame`. No system calls, so it can be
/// fed synthetic signals.
final class AudioPulseAnalyzer {
    static let fftSize = 1024
    static let bandCount = 24
    static let bandRange: ClosedRange<Float> = 60...8000
    static let bassRange: ClosedRange<Float> = 40...150

    static let attack: Float = 0.025
    static let release: Float = 0.220
    /// How fast the reference loudness forgets a loud passage.
    static let peakDecay: Float = 6
    /// Amplitudes below this (-60 dBFS) are noise.
    static let gate: Float = 0.001
    /// A passage is never scaled up as if its peak were quieter than this, so
    /// background hiss is not stretched to full motion.
    static let quietestPeak: Float = 0.008

    /// A band this far below the loudest one (-34 dB) is leakage or near silence,
    /// not something to stretch to full motion. Treble sits well above it.
    static let quietestBand: Float = 0.02

    private let setup: FFTSetup
    private let log2n = vDSP_Length(10)
    private var window = [Float](repeating: 0, count: fftSize)
    private var windowed = [Float](repeating: 0, count: fftSize)
    private var real = [Float](repeating: 0, count: fftSize / 2)
    private var imaginary = [Float](repeating: 0, count: fftSize / 2)
    private var power = [Float](repeating: 0, count: fftSize / 2)

    /// This step's raw amplitude per band.
    private(set) var amplitudes = [Float](repeating: 0, count: bandCount)
    /// How much louder the spectrum got since the last step, on a log scale.
    private(set) var onset: (low: Float, mid: Float, all: Float) = (0, 0, 0)
    /// Sudden sound where a guitar's upstroke lives, and where a snare's body does.
    /// Measured in plain amplitude, so a quiet hi-hat does not pass for a guitar.
    private(set) var chop: Float = 0
    private(set) var body: Float = 0
    static let chopRange: ClosedRange<Float> = 1000...5000
    static let bodyRange: ClosedRange<Float> = 150...300
    private var lastAmplitudes = [Float](repeating: 0, count: fftSize / 2)
    private var logSpectrum = [Float](repeating: 0, count: fftSize / 2)
    private var hasSpectrum = false

    // bands, then bass, then energy
    private var peaks = [Float](repeating: 0, count: bandCount + 2)
    private var levels = [Float](repeating: 0, count: bandCount + 2)

    init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&window, vDSP_Length(Self.fftSize), Int32(vDSP_HANN_DENORM))
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func reset() {
        peaks = peaks.map { _ in 0 }
        levels = levels.map { _ in 0 }
    }

    /// `samples` must hold `fftSize` values; nil means no sound is arriving and
    /// everything falls back to rest.
    func process(_ samples: [Float]?, sampleRate: Double, dt: TimeInterval) -> AudioPulseFrame {
        var raw = [Float](repeating: 0, count: levels.count)
        if let samples, samples.count == Self.fftSize, sampleRate > 0 {
            transform(samples)
            let binWidth = Float(sampleRate) / Float(Self.fftSize)
            for band in 0..<Self.bandCount {
                let edges = Self.bandEdges(band)
                raw[band] = amplitude(from: edges.lowerBound / binWidth, to: edges.upperBound / binWidth)
            }
            raw[Self.bandCount] = amplitude(from: Self.bassRange.lowerBound / binWidth,
                                            to: Self.bassRange.upperBound / binWidth)
            amplitudes = Array(raw[0..<Self.bandCount])
            measureOnset(binWidth: binWidth)
            var rms: Float = 0
            vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
            raw[Self.bandCount + 1] = rms
        } else {
            hasSpectrum = false
            chop = 0
            body = 0
        }

        let step = Float(max(0, min(0.1, dt)))
        for i in raw.indices { peaks[i] = max(raw[i], peaks[i] * exp(-step / Self.peakDecay)) }
        let floor = max(Self.quietestPeak, Self.quietestBand * (peaks.max() ?? 0))
        for i in raw.indices {
            let reference = max(peaks[i], floor)
            let target = raw[i] <= Self.gate ? 0 : min(1, (raw[i] - Self.gate) / (reference - Self.gate))
            let time = target > levels[i] ? Self.attack : Self.release
            levels[i] += (target - levels[i]) * (1 - exp(-step / time))
        }
        return AudioPulseFrame(bands: Array(levels[0..<Self.bandCount]),
                               bass: levels[Self.bandCount], energy: levels[Self.bandCount + 1])
    }

    static func bandEdges(_ band: Int) -> ClosedRange<Float> {
        let ratio = bandRange.upperBound / bandRange.lowerBound
        let low = bandRange.lowerBound * pow(ratio, Float(band) / Float(bandCount))
        let high = bandRange.lowerBound * pow(ratio, Float(band + 1) / Float(bandCount))
        return low...high
    }

    private func transform(_ samples: [Float]) {
        vDSP_vmul(samples, 1, window, 1, &windowed, 1, vDSP_Length(Self.fftSize))
        real.withUnsafeMutableBufferPointer { re in
            imaginary.withUnsafeMutableBufferPointer { im in
                var split = DSPSplitComplex(realp: re.baseAddress!, imagp: im.baseAddress!)
                windowed.withUnsafeBytes {
                    vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1,
                              vDSP_Length(Self.fftSize / 2))
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                split.imagp[0] = 0  // Nyquist shares this slot with DC
                vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(Self.fftSize / 2))
            }
        }
        // A full-scale sine reads as 1 after the window's gain of one half
        var scale = 4 / Float(Self.fftSize * Self.fftSize)
        vDSP_vsmul(power, 1, &scale, &power, 1, vDSP_Length(Self.fftSize / 2))
    }

    private func measureOnset(binWidth: Float) {
        var sums: (low: Float, mid: Float, all: Float) = (0, 0, 0)
        var counts: (low: Float, mid: Float, all: Float) = (0, 0, 0)
        let last = min(power.count - 1, Int(8000 / binWidth))
        chop = 0
        body = 0
        for bin in 1...max(1, last) {
            let amplitude = sqrt(power[bin])
            let jump = hasSpectrum ? max(0, amplitude - lastAmplitudes[bin]) : 0
            lastAmplitudes[bin] = amplitude
            let now = log(1 + 1000 * amplitude)
            let rise = hasSpectrum ? max(0, now - logSpectrum[bin]) : 0
            logSpectrum[bin] = now
            let frequency = Float(bin) * binWidth
            sums.all += rise; counts.all += 1
            if Self.chopRange.contains(frequency) { chop += jump }
            if Self.bodyRange.contains(frequency) { body += jump }
            if frequency >= 40, frequency <= 150 { sums.low += rise; counts.low += 1 }
            if frequency >= 1500, frequency <= 6000 { sums.mid += rise; counts.mid += 1 }
        }
        hasSpectrum = true
        onset = (sums.low / max(1, counts.low), sums.mid / max(1, counts.mid), sums.all / max(1, counts.all))
    }

    /// The loudest bin between two fractional bin positions. The lowest bands
    /// are narrower than one bin, so the ends are interpolated.
    private func amplitude(from low: Float, to high: Float) -> Float {
        func at(_ position: Float) -> Float {
            let p = min(max(1, position), Float(power.count - 1))
            let i = min(Int(p), power.count - 2)
            return power[i] + (power[i + 1] - power[i]) * (p - Float(i))
        }
        var loudest = max(at(low), at(high))
        var bin = max(1, Int(low.rounded(.up)))
        while Float(bin) <= high, bin < power.count {
            loudest = max(loudest, power[bin])
            bin += 1
        }
        return sqrt(loudest)
    }
}
