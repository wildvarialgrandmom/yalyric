import AppKit
import Combine
import QuartzCore

/// Runs the audio pulse: one tap and one analysis, shared by every overlay.
@MainActor
final class AudioPulseController: NSObject, ObservableObject {
    static let shared = AudioPulseController()

    static var isSupported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Shown under the switch in Settings; nil while all is well.
    @Published private(set) var notice: String?

    /// Called on every display refresh with what the music is doing. Returns
    /// whether anything is still moving.
    var onFrame: ((AudioPulseFrame, TimeInterval) -> Bool)?

    private let analyzer = AudioPulseAnalyzer()
    private var samples = [Float](repeating: 0, count: AudioPulseAnalyzer.fftSize)
    private var sampleRate: Double = 48000
    private var stopLinkAction: (() -> Void)?  // `CADisplayLink` is macOS 14 and the app runs on 13
    private weak var linkedView: NSView?
    private var lastTick: CFTimeInterval = 0
    private var lastWritten = 0
    private var lastAudio: CFTimeInterval = 0
    private var tapStorage: AnyObject?
    private(set) var isListening = false

    // Detecting a tap that runs but hears only zeros
    private var silence = SilenceWatch()

    /// Starts or stops listening. Safe to call as often as convenient.
    func update(listen: Bool, view: NSView?) {
        guard #available(macOS 14.2, *) else { return }
        if listen, let view {
            if !isListening {
                isListening = true
                silence = SilenceWatch()
                let tap = self.tap
                tap.start()
            }
            startLink(on: view)
        } else if isListening {
            isListening = false
            notice = nil
            tap.stop()
            // The link keeps running until the text has settled, then stops itself
        }
    }

    func shutDown() {
        guard #available(macOS 14.2, *), isListening else { return }
        isListening = false
        stopLink()
        tap.stopAndWait()
    }

    @available(macOS 14.2, *)
    private var tap: SpotifyAudioTap {
        if let tap = tapStorage as? SpotifyAudioTap { return tap }
        let tap = SpotifyAudioTap()
        tap.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        tapStorage = tap
        return tap
    }

    @available(macOS 14.2, *)
    private func handle(_ event: SpotifyAudioTap.Event) {
        guard isListening else { return }
        switch event {
        case .started(let rate):
            sampleRate = rate
            lastWritten = 0
            silence.restarted(at: CACurrentMediaTime())
        case .noSource:
            YalyricLog.info("[yalyric] Audio pulse: no Spotify audio process yet")
        case .failed(let reason):
            YalyricLog.error("[yalyric] Audio pulse: \(reason)")
            silence.restarted(at: CACurrentMediaTime())
        }
    }

    // MARK: - Display refresh

    @available(macOS 14.0, *)
    private func startLink(on view: NSView) {
        guard stopLinkAction == nil || linkedView !== view else { return }
        stopLink()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        stopLinkAction = { link.invalidate() }
        linkedView = view
        lastTick = 0
    }

    private func stopLink() {
        stopLinkAction?()
        stopLinkAction = nil
        linkedView = nil
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let dt = lastTick == 0 ? 1.0 / 60 : now - lastTick
        lastTick = now

        var heard = false
        if #available(macOS 14.2, *), isListening {
            let written = tap.ring.readLatest(into: &samples)
            if written != lastWritten { lastAudio = now; lastWritten = written }
            heard = written > 0 && now - lastAudio < 0.1  // a stalled stream repeats old samples
            watchForSilence(now: now)
        }
        let frame = analyzer.process(heard ? samples : nil, sampleRate: sampleRate, dt: dt)
        let moving = onFrame?(frame, dt) ?? false
        if !isListening, frame.isSilent, !moving {
            analyzer.reset()
            stopLink()
        }
    }

    @available(macOS 14.2, *)
    private func watchForSilence(now: CFTimeInterval) {
        switch silence.step(now: now, heard: tap.ring.takeHeardSound()) {
        case .hearing:
            if notice != nil { notice = nil }
        case .waiting:
            break
        case .silent(let retry):
            let text = "No sound from Spotify is reaching yalyric. Allow yalyric in System Settings → "
                + "Privacy & Security → Screen & System Audio Recording, and check Spotify is playing on this Mac."
            if notice != text {
                notice = text
                YalyricLog.info("[yalyric] Audio pulse: only silence received")
            }
            if retry { tap.rebuild() }
        }
    }
}

/// A refused permission is not reported as an error: every call succeeds and the
/// samples are all zero. This decides when silence has lasted too long to be
/// music, and when to try again, a few times only.
struct SilenceWatch {
    static let patience: TimeInterval = 5
    static let retryDelays: [TimeInterval] = [5, 15, 60]

    enum Verdict: Equatable { case hearing, waiting, silent(retry: Bool) }

    private var since: TimeInterval?
    private var retries = 0

    mutating func restarted(at now: TimeInterval) { since = now }

    mutating func step(now: TimeInterval, heard: Bool) -> Verdict {
        if heard {
            since = now
            retries = 0
            return .hearing
        }
        guard let since else { return .waiting }  // not started: the prompt may be open
        guard now - since >= Self.patience else { return .waiting }
        if retries < Self.retryDelays.count, now - since >= Self.patience + Self.retryDelays[retries] {
            retries += 1
            self.since = nil
            return .silent(retry: true)
        }
        return .silent(retry: false)
    }
}
