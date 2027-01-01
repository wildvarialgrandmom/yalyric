import XCTest
@testable import yalyricLib

final class AudioPulseTests: XCTestCase {
    private let rate = 48000.0

    private func sine(_ frequency: Double, amplitude: Double, from time: Double) -> [Float] {
        (0..<AudioPulseAnalyzer.fftSize).map { index -> Float in
            let now: Double = time + Double(index) / rate
            return Float(amplitude * sin(2 * Double.pi * frequency * now))
        }
    }

    private func play(_ analyzer: AudioPulseAnalyzer, seconds: Double, _ signal: (Double) -> [Float]?) -> AudioPulseFrame {
        var frame = AudioPulseFrame.silent
        for i in 0..<Int(seconds * 60) {
            frame = analyzer.process(signal(Double(i) / 60), sampleRate: rate, dt: 1.0 / 60)
        }
        return frame
    }

    func testEachToneLightsItsOwnBand() {
        for band in [6, 12, 18, 23] {
            let edges = AudioPulseAnalyzer.bandEdges(band)
            let tone = Double((edges.lowerBound * edges.upperBound).squareRoot())
            let frame = play(AudioPulseAnalyzer(), seconds: 0.5) { self.sine(tone, amplitude: 0.3, from: $0) }
            XCTAssertGreaterThan(frame.bands[band], 0.9)
            XCTAssertLessThan(frame.bands[band > 11 ? 2 : 20], 0.1)
        }
    }

    func testBassFollowsLowTonesOnly() {
        let low = play(AudioPulseAnalyzer(), seconds: 0.5) { self.sine(80, amplitude: 0.3, from: $0) }
        let high = play(AudioPulseAnalyzer(), seconds: 0.5) { self.sine(2000, amplitude: 0.3, from: $0) }
        XCTAssertGreaterThan(low.bass, 0.9)
        XCTAssertLessThan(high.bass, 0.1)
    }

    func testSilenceAndHissStayStill() {
        let zero = play(AudioPulseAnalyzer(), seconds: 0.5) { _ in [Float](repeating: 0, count: 1024) }
        XCTAssertTrue(zero.isSilent)
        let hiss = play(AudioPulseAnalyzer(), seconds: 0.5) { self.sine(3000, amplitude: 0.0008, from: $0) }
        XCTAssertTrue(hiss.isSilent)
    }

    func testQuietSongsMoveAsMuchAsLoudOnes() {
        let quiet = play(AudioPulseAnalyzer(), seconds: 0.5) { self.sine(80, amplitude: 0.03, from: $0) }
        XCTAssertGreaterThan(quiet.bass, 0.9)
    }

    func testRisesFastAndFallsSlowly() {
        let analyzer = AudioPulseAnalyzer()
        let attack = play(analyzer, seconds: 0.05) { self.sine(80, amplitude: 0.3, from: $0) }
        XCTAssertGreaterThan(attack.bass, 0.8)
        let falling = play(analyzer, seconds: 0.1) { _ in nil }
        XCTAssertGreaterThan(falling.bass, 0.4)
        XCTAssertTrue(play(analyzer, seconds: 2) { _ in nil }.isSilent)
    }

    func testBassLiftsTheMiddleAndTrebleTheEnds() {
        var bands = [Float](repeating: 0, count: 24)
        bands[0] = 1; bands[1] = 1
        let low = PulseMotion.lifts(count: 11, bands: bands)
        XCTAssertEqual(low.firstIndex(of: low.max()!), 5)
        XCTAssertEqual(low[0], 0, accuracy: 0.001)
        bands = [Float](repeating: 0, count: 24)
        bands[23] = 1
        let high = PulseMotion.lifts(count: 11, bands: bands)
        XCTAssertEqual(high[5], 0, accuracy: 0.001)
        XCTAssertGreaterThan(high[0], 0)
        XCTAssertEqual(high[0], high[10], accuracy: 0.001)
    }

    func testLiftsHandleAnyLength() {
        let full = [Float](repeating: 1, count: 24)
        for count in [1, 2, 3, 24, 60] {
            let lifts = PulseMotion.lifts(count: count, bands: full)
            XCTAssertEqual(lifts.count, count)
            for lift in lifts { XCTAssertEqual(lift, 1, accuracy: 0.001) }
        }
        XCTAssertTrue(PulseMotion.lifts(count: 0, bands: full).isEmpty)
    }

    func testLinesAreCutIntoWords() {
        XCTAssertEqual(PulseMotion.wordStarts(in: "don't stop, now"), [0, 6, 12])
        XCTAssertEqual(PulseMotion.wordStarts(in: "a well-known (old) song!"), [0, 2, 13, 19])
        XCTAssertEqual(PulseMotion.wordStarts(in: "fly 🌙 high"), [0, 4, 7])
        XCTAssertEqual(PulseMotion.wordStarts(in: "今天天气很好").prefix(3), [0, 2, 4])
        XCTAssertEqual(PulseMotion.wordStarts(in: "「夜」"), [0])
        XCTAssertEqual(PulseMotion.wordStarts(in: "♪"), [0])
        XCTAssertEqual(PulseMotion.wordStarts(in: ""), [])
        let japanese = PulseMotion.wordStarts(in: "東京の夜は明るい。")
        XCTAssertEqual(japanese.prefix(2), [0, 2])
        XCTAssertLessThan(japanese.count, 8)
    }

    func testEveryWordHasItsOwnManner() {
        let seed = PulseMotion.seed(track: "abc", line: 3)
        XCTAssertEqual(PulseMotion.manners(count: 9, seed: seed), PulseMotion.manners(count: 9, seed: seed))
        XCTAssertFalse(PulseMotion.manners(count: 9, seed: seed) == PulseMotion.manners(count: 9, seed: PulseMotion.seed(track: "abc", line: 4)))
        let many = (0..<2000).flatMap { PulseMotion.manners(count: 5, seed: PulseMotion.seed(track: "abc", line: $0)) }
        func check(_ values: [Double], _ mean: Double, _ spread: Double) {
            let found = values.reduce(0, +) / Double(values.count)
            let deviation = (values.reduce(0) { $0 + ($1 - found) * ($1 - found) } / Double(values.count)).squareRoot()
            XCTAssertEqual(found, mean, accuracy: spread * 0.05)
            XCTAssertEqual(deviation, spread * 0.88, accuracy: spread * 0.04)  // cutting at two deviations narrows it
            XCTAssertLessThan(values.map { abs($0 - mean) }.max()!, spread * 2.0001)
        }
        check(many.map(\.angle), 0, PulseMotion.angleSpread)
        check(many.map(\.rate), 1, PulseMotion.rateSpread)
        check(many.map(\.size), 1, PulseMotion.sizeSpread)
        check(many.map(\.phase), 0, PulseMotion.phaseSpread)
    }

    func testWordsNeverTouchOrLeave() {
        let halves = [30.0, 8, 55, 20, 12]
        var rest: [Double] = [], edge = 0.0
        for half in halves { rest.append(edge + half); edge += half * 2 + 4 }
        let still = PulseMotion.keepApart(rest: rest, halves: halves, shifts: [0, 0, 0, 0, 0], growth: [0, 0, 0, 0, 0], low: -12, high: edge)
        XCTAssertEqual(still.shifts.map(abs).max()!, 0, accuracy: 1e-9)
        for seed in 0..<200 {
            let shifts = halves.indices.map { 40 * PulseMotion.random($0, seed, 1) }
            let growth = halves.indices.map { 6 + 6 * PulseMotion.random($0, seed, 2) }
            let placed = PulseMotion.keepApart(rest: rest, halves: halves, shifts: shifts, growth: growth, low: -12, high: edge + 8)
            let left = halves.indices.map { rest[$0] + placed.shifts[$0] - halves[$0] - growth[$0] * placed.growth }
            let right = halves.indices.map { rest[$0] + placed.shifts[$0] + halves[$0] + growth[$0] * placed.growth }
            XCTAssertTrue(zip(right, left.dropFirst()).allSatisfy { $0 <= $1 + 1e-6 })
            XCTAssertTrue(left[0] >= -12 - 1e-6 && right[4] <= edge + 8 + 1e-6)
        }
    }

    func testRingKeepsTheNewestSamplesAndMixesToMono() {
        let ring = AudioRing(capacity: 8)
        XCTAssertFalse(ring.takeHeardSound())
        for i in 0..<6 {
            let frames: [Float] = [Float(i), Float(i) + 2, Float(i) + 0.5, Float(i) + 2.5]
            ring.write(frames, frames: 2, channels: 2)
        }
        var cursor = 0
        XCTAssertEqual(ring.read(after: &cursor).suffix(4), [5, 5.5, 6, 6.5])
        XCTAssertEqual(cursor, 12)
        XCTAssertTrue(ring.read(after: &cursor).isEmpty)
        XCTAssertTrue(ring.takeHeardSound())
        XCTAssertFalse(ring.takeHeardSound())
    }

    func testOnlySpotifyIsTapped() throws {
        guard #available(macOS 14.2, *) else { return }
        XCTAssertTrue(SpotifyAudioTap.isSpotify(bundleID: "com.spotify.client"))
        XCTAssertTrue(SpotifyAudioTap.isSpotify(bundleID: "com.spotify.client.helper"))
        XCTAssertFalse(SpotifyAudioTap.isSpotify(bundleID: "com.spotify.clientele"))
        XCTAssertFalse(SpotifyAudioTap.isSpotify(bundleID: ""))
    }

    func testSilenceRetriesAFewTimesOnly() {
        var watch = SilenceWatch()
        XCTAssertEqual(watch.step(now: 100, heard: false), .waiting)
        watch.restarted(at: 0)
        XCTAssertEqual(watch.step(now: 4, heard: false), .waiting)
        XCTAssertEqual(watch.step(now: 5, heard: false), .silent(retry: false))
        var now = 0.0, retries: [Double] = []
        while now < 600 {
            now += 0.5
            if watch.step(now: now, heard: false) == .silent(retry: true) {
                retries.append(now)
                watch.restarted(at: now)
            }
        }
        XCTAssertEqual(retries, [10, 30, 95])
        XCTAssertEqual(watch.step(now: 601, heard: true), .hearing)
    }
}
