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

    private var engine = AudioPulseEngine(sampleRate: 48000)
    private var clock = BeatClock()
    private var outputLatency: TimeInterval = 0
    /// What was heard live, waiting for the speakers to catch up.
    private var moments = MomentQueue()
    private var stopLinkAction: (() -> Void)?  // `CADisplayLink` is macOS 14 and the app runs on 13
    private weak var linkedView: NSView?
    private var lastTick: CFTimeInterval = 0
    private var cursor = 0
    private var hasHeard = false
    private var lastAudio: CFTimeInterval = 0
    private var tapStorage: AnyObject?
    private var traceFile: FileHandle?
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
        case .started(let rate, let latency):
            engine = AudioPulseEngine(sampleRate: rate)
            engine.trace = openTrace()
            outputLatency = latency
            moments = MomentQueue()
            cursor = 0
            hasHeard = false
            silence.restarted(at: CACurrentMediaTime())
        case .noSource:
            YalyricLog.info("[yalyric] Audio pulse: no Spotify audio process or output device yet")
        case .failed(let reason):
            YalyricLog.error("[yalyric] Audio pulse: \(reason)")
            silence.restarted(at: CACurrentMediaTime())
        }
    }

    /// `defaults write com.yalyric.app debug.audioPulseTrace -bool true` writes what
    /// the detectors saw, a line of numbers per step, to the temporary folder.
    /// Loudness and onset strengths only: no sound can be rebuilt from it.
    private func openTrace() -> ((String) -> Void)? {
        traceFile = nil
        guard UserDefaults.standard.bool(forKey: "debug.audioPulseTrace") else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("yalyric-pulse-trace.txt")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        traceFile = try? FileHandle(forWritingTo: url)
        YalyricLog.info("[yalyric] Audio pulse: tracing to \(url.path)")
        return { [weak self] line in self?.traceFile?.write(Data((line + "\n").utf8)) }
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

        if #available(macOS 14.2, *), isListening {
            let samples = tap.ring.read(after: &cursor)
            if !samples.isEmpty {
                lastAudio = now
                engine.feed(samples)
            } else if now - lastAudio > 0.1 {
                engine.idle(dt)
            }
            watchForSilence(now: now)
        } else {
            engine.idle(dt)
        }
        for event in engine.takeEvents() { note(event) }

        var frame = engine.frame
        // Later than the sound, as the user has set it; negative for earlier
        let offset = Double(ThemeManager.shared.theme.audioPulseOffset) / 1000
        let wait = outputLatency - Self.pipelineDelay + offset
        // The beat is predicted, so it can also come early; the rest only late
        clock.advance(to: frame, lead: -wait, dt: dt)
        frame.beat = clock.beat
        moments.pass(&frame, now: now, delay: max(0, wait))

        let moving = onFrame?(frame, dt) ?? false
        if !isListening, frame.isSilent, !moving {
            engine.restart()
            stopLink()
        }
    }

    /// From a sound passing through the tap to its movement reaching the screen:
    /// half an analysis window, a step, and a frame or two.
    private static let pipelineDelay: TimeInterval = 0.035

    /// Numbers only; the sound itself is never kept.
    private func note(_ event: AudioPulseEngine.Event) {
        switch event {
        case .groove(let tempo, let offbeat):
            YalyricLog.info(String(format: "[yalyric] Audio pulse: groove at %.0f BPM, off-beat %.1f", tempo, offbeat))
        case .grooveEnded(let offbeat, let error):
            YalyricLog.info(String(format: "[yalyric] Audio pulse: groove ended, off-beat %.1f, phase error %.0f ms median, %.0f ms worst",
                                   offbeat, (error?.median ?? 0) * 1000, (error?.worst ?? 0) * 1000))
        case .burst(let rise):
            YalyricLog.info(String(format: "[yalyric] Audio pulse: burst (%+.1f dB)", rise))
        }
    }

    // MARK: - Jumps in playback

    private var lastPosition: (track: String, position: TimeInterval, at: CFTimeInterval)?

    /// A new song or a seek is not a change in the music, so start afresh.
    func notePlayback(track: String, position: TimeInterval) {
        let now = CACurrentMediaTime()
        // The same poll arrives more than once; see `OverlayWindow.updateFill`
        if let last = lastPosition, last.track == track, last.position == position { return }
        if let last = lastPosition,
           last.track != track || abs(position - last.position - (now - last.at)) > 1.5 {
            engine.restart()
        }
        lastPosition = (track, position, now)
        traceFile?.write(Data(String(format: "# %.2f\n", position).utf8))
    }

    @available(macOS 14.2, *)
    private func watchForSilence(now: CFTimeInterval) {
        switch silence.step(now: now, heard: tap.ring.takeHeardSound()) {
        case .hearing:
            if !hasHeard {
                hasHeard = true
                YalyricLog.info("[yalyric] Audio pulse: hearing Spotify")
            }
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

/// Holds back what the detectors hear as it happens: bursts, hits and stops.
struct MomentQueue {
    private struct Moment: Equatable {
        var bursts = 0, accents = 0
        var isExploding = false, isHeld = false
    }

    private var waiting: [(due: TimeInterval, moment: Moment)] = []
    private var shown = Moment()

    mutating func pass(_ frame: inout AudioPulseFrame, now: TimeInterval, delay: TimeInterval) {
        let heard = Moment(bursts: frame.burstCount, accents: frame.accentCount, isExploding: frame.isExploding, isHeld: frame.isHeld)
        if heard != (waiting.last?.moment ?? shown) { waiting.append((now + delay, heard)) }
        while let next = waiting.first, min(next.due, now + delay) <= now {
            shown = next.moment
            waiting.removeFirst()
        }
        frame.burstCount = shown.bursts
        frame.accentCount = shown.accents
        frame.isExploding = shown.isExploding
        frame.isHeld = shown.isHeld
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
