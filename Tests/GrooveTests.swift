import XCTest
@testable import yalyricLib

/// Synthetic songs: simple drums, guitar and noise with a fixed random seed.
struct TestSong {
    static let rate = 48000.0
    private(set) var samples: [Float]
    private var seed: UInt64 = 7

    init(seconds: Double) { samples = [Float](repeating: 0, count: Int(seconds * Self.rate)) }

    private mutating func noise() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double(seed >> 33) / Double(1 << 30) - 1
    }

    private mutating func add(at time: Double, length: Double, _ value: (Double, Double) -> Double) {
        let start = Int(time * Self.rate)
        for i in 0..<Int(length * Self.rate) where start + i >= 0 && start + i < samples.count {
            samples[start + i] += Float(value(Double(i) / Self.rate, noise()))
        }
    }

    mutating func kick(_ time: Double, _ gain: Double = 0.5) {
        add(at: time, length: 0.15) { t, _ in gain * exp(-t * 25) * sin(2 * Double.pi * 70 * t) }
    }

    mutating func snare(_ time: Double, _ gain: Double = 0.35) {
        add(at: time, length: 0.15) { t, n in
            let tone: Double = 0.4 * sin(2 * Double.pi * 190 * t)
            return gain * exp(-t * 30) * (n + tone)
        }
    }

    mutating func hat(_ time: Double, _ gain: Double = 0.06) {
        add(at: time, length: 0.04) { t, n in gain * exp(-t * 90) * n }
    }

    /// A short scratchy chord, the ska upstroke.
    mutating func chop(_ time: Double, _ gain: Double = 0.25) {
        add(at: time, length: 0.07) { t, n in
            var chord = 0.3 * n
            for f in [440.0, 554, 660, 1320, 2217, 3300] { chord += 0.25 * sin(2 * Double.pi * f * t) }
            return gain * exp(-t * 30) * chord
        }
    }

    mutating func pad(_ time: Double, _ length: Double, _ gain: Double) {
        add(at: time, length: length) { t, _ in
            let root: Double = sin(2 * Double.pi * 220 * t), fifth: Double = sin(2 * Double.pi * 330 * t)
            return gain * min(1, t / 0.5) * (root + fifth)
        }
    }

    mutating func hiss(_ time: Double, _ length: Double, _ gain: Double) {
        add(at: time, length: length) { _, n in gain * n }
    }

    mutating func ska(from start: Double, to end: Double, tempo: Double, gain: Double = 1) {
        let beat = 60 / tempo
        var time = start
        while time < end - 0.01 {
            kick(time, 0.5 * gain)
            chop(time + beat / 2, 0.25 * gain)
            time += beat
        }
    }

    mutating func rock(from start: Double, to end: Double, tempo: Double, gain: Double = 1) {
        let beat = 60 / tempo
        var time = start, count = 0
        while time < end - 0.01 {
            if count % 2 == 0 { kick(time, 0.5 * gain) } else { snare(time, 0.35 * gain) }
            hat(time, 0.06 * gain)
            hat(time + beat / 2, 0.06 * gain)
            time += beat
            count += 1
        }
    }

    enum Style: CaseIterable { case ska, loudSka, eighths, dBeat, doubleTime, fourOnTheFloor }

    /// Whole bands at one tempo. `loudSka` buries the guitar under kick, snare and noise.
    mutating func band(_ style: Style, from start: Double, to end: Double, tempo: Double, gain: Double = 1) {
        let eighth = 30 / tempo
        var time = start, count = 0
        if style == .loudSka { hiss(start, end - start, 0.02) }
        while time < end - 0.01 {
            let isBeat = count % 2 == 0, beat = count / 2
            switch style {
            case .ska, .loudSka:
                let drums = gain * (style == .loudSka ? 1.6 : 1)
                if isBeat { if beat % 2 == 0 { kick(time, 0.5 * drums) } else { kick(time, 0.3 * drums); snare(time, 0.35 * drums) } }
                else { chop(time, 0.22 * gain) }
                hat(time, 0.04 * gain)
            case .eighths:
                if isBeat { if beat % 2 == 0 { kick(time, 0.5 * gain) } else { snare(time, 0.35 * gain) } }
                chop(time, 0.22 * gain)
            case .dBeat:
                if [0, 3, 5].contains(count % 8) { kick(time) }
                if count % 4 == 2 { snare(time) }
                chop(time, 0.15)
            case .doubleTime:
                if isBeat { kick(time) } else { snare(time) }
                chop(time, 0.12)
            case .fourOnTheFloor:
                if isBeat { kick(time) }
                if count % 4 == 2 { snare(time, 0.2) }
                hat(time, 0.06)
            }
            time += eighth
            count += 1
        }
    }

    /// Drums at half the speed, as when a punk song opens up: the beat is the same.
    mutating func halfTime(from start: Double, to end: Double, tempo: Double) {
        let beat = 60 / tempo
        var time = start, count = 0
        while time < end - 0.01 {
            if count % 4 == 0 { kick(time) } else if count % 4 == 2 { snare(time) }
            hat(time, 0.05)
            time += beat
            count += 1
        }
    }

    /// Kick and snare away from where they usually fall, over sixteenth hats.
    mutating func syncopated(from start: Double, to end: Double, tempo: Double) {
        let sixteenth = 15 / tempo
        var time = start, count = 0
        while time < end - 0.01 {
            switch count % 16 {
            case 0, 6, 10: kick(time)
            case 4, 12: snare(time)
            case 7, 14: chop(time, 0.1)
            default: break
            }
            hat(time, count % 2 == 0 ? 0.07 : 0.04)
            time += sixteenth
            count += 1
        }
    }

    mutating func wall(_ time: Double, _ length: Double, _ gain: Double = 0.2) { hiss(time, length, gain) }
}

struct Listening {
    var bursts: [Double] = []
    var grooveStart: Double?
    var grooveEnd: Double?
    var grooveEnds = 0
    var tempo = 0.0
    var confidence = 0.0
    var offbeat = 0.0
    var ska = 0.0
    var straight = 0.0
    var loudestGroove = 0.0
    /// Seconds spent in burst passages.
    var exploding = 0.0
    /// Distance from the nearest true beat, in beats, over the last seconds.
    var beatErrors: [Double] = []

    init(_ song: TestSong, trueTempo: Double? = nil) {
        let engine = AudioPulseEngine(sampleRate: TestSong.rate)
        let chunk = 512
        var start = 0
        while start + chunk <= song.samples.count {
            engine.feed(Array(song.samples[start..<(start + chunk)]))
            start += chunk
            let now = Double(start) / TestSong.rate
            for event in engine.takeEvents() {
                switch event {
                case .burst: bursts.append(now)
                case .groove: if grooveStart == nil { grooveStart = now }
                case .grooveEnded: grooveEnd = now; grooveEnds += 1
                }
            }
            if engine.frame.isExploding { exploding += Double(chunk) / TestSong.rate }
            loudestGroove = max(loudestGroove, engine.frame.groove)
            if engine.groove.isGrooving {
                tempo = engine.groove.tempo ?? 0
                confidence = engine.groove.confidence
                offbeat = engine.groove.offbeat
                ska = engine.groove.ska
                straight = engine.groove.straight
                if let trueTempo, let grooveStart, now > grooveStart + 2 {
                    let error = engine.frame.beat - now * trueTempo / 60
                    beatErrors.append(error - error.rounded())
                }
            }
        }
    }
}

final class GrooveTests: XCTestCase {
    func testSkaBeat() {
        var song = TestSong(seconds: 16)
        song.ska(from: 0, to: 16, tempo: 180)
        let heard = Listening(song, trueTempo: 180)
        XCTAssertLessThan(heard.grooveStart ?? 99, 6)
        XCTAssertNil(heard.grooveEnd)
        XCTAssertEqual(heard.tempo, 180, accuracy: 1)
        XCTAssertGreaterThan(heard.offbeat, 0.8)
        XCTAssertEqual(heard.bursts.count, 0)
        // Within 30ms of the true beat, before the display lead is added
        XCTAssertLessThan(heard.beatErrors.map(abs).max() ?? 1, 0.03 * 3)
    }

    func testRockBeatIsNotOffbeat() {
        var song = TestSong(seconds: 16)
        song.rock(from: 0, to: 16, tempo: 110)
        let heard = Listening(song, trueTempo: 110)
        XCTAssertEqual(heard.tempo, 110, accuracy: 1)
        XCTAssertLessThan(heard.offbeat, 0.2)
        XCTAssertEqual(heard.bursts.count, 0)
        XCTAssertLessThan(heard.beatErrors.map(abs).max() ?? 1, 0.03 * 110 / 60)
    }

    func testOnlySkaIsSka() {
        for tempo in [120.0, 172, 185, 204] {
            for style in TestSong.Style.allCases {
                var song = TestSong(seconds: 12)
                song.band(style, from: 0, to: 12, tempo: tempo)
                let heard = Listening(song)
                let isSka = style == .ska || style == .loudSka
                XCTAssertEqual(heard.ska, isSka ? 1 : 0, accuracy: 0.05)
                XCTAssertEqual(heard.straight, isSka ? 0 : 1, accuracy: 0.05)
            }
        }
    }

    func testSkaGivesWayToPunkAndBack() {
        let beat = 60 / 172.0
        var song = TestSong(seconds: 30)
        song.band(.ska, from: 0, to: 28 * beat, tempo: 172)
        song.band(.eighths, from: 28 * beat, to: 56 * beat, tempo: 172)
        song.band(.ska, from: 56 * beat, to: 30, tempo: 172)
        let engine = AudioPulseEngine(sampleRate: TestSong.rate)
        var changes: [(Double, String)] = []
        var previous = AudioPulseFrame.silent
        for start in stride(from: 0, to: song.samples.count - 480, by: 480) {
            engine.feed(Array(song.samples[start..<(start + 480)]))
            let frame = engine.frame
            // Nothing jumps
            XCTAssertLessThan(abs(frame.ska - previous.ska), 0.1)
            XCTAssertLessThan(frame.ska + frame.straight, 1.001)
            let name = frame.ska > 0.5 ? "ska" : frame.straight > 0.5 ? "straight" : ""
            if !name.isEmpty, name != changes.last?.1 { changes.append((Double(start) / TestSong.rate, name)) }
            previous = frame
        }
        XCTAssertEqual(changes.map(\.1), ["ska", "straight", "ska"])
        if changes.count == 3 {
            XCTAssertLessThan(changes[1].0 - 28 * beat, 5)
            XCTAssertLessThan(changes[2].0 - 56 * beat, 5)
        }
    }

    func testFastPunk() {
        var song = TestSong(seconds: 12)
        song.rock(from: 0, to: 12, tempo: 200)
        XCTAssertEqual(Listening(song).tempo, 200, accuracy: 1)
    }

    func testSyncopatedPopKeepsItsBeat() {
        var song = TestSong(seconds: 20)
        song.syncopated(from: 0, to: 20, tempo: 105)
        let heard = Listening(song)
        // Half or double is the same beat; a dotted one is not
        if heard.tempo > 0 {
            let octaves = log2(heard.tempo / 105)
            XCTAssertLessThan(abs(octaves - octaves.rounded()), 0.03)
        }
        XCTAssertEqual(heard.bursts.count, 0)
    }

    func testGrooveSurvivesAFillAndNewSections() {
        var song = TestSong(seconds: 36)
        let beat = 60.0 / 172
        song.wall(0, 36, 0.05)
        song.rock(from: 0, to: 32 * beat, tempo: 172)
        for i in 0..<16 { song.snare((32 + Double(i) / 4) * beat, 0.3) }
        song.halfTime(from: 36 * beat, to: 60 * beat, tempo: 172)
        song.ska(from: 60 * beat, to: 36, tempo: 172)
        let heard = Listening(song, trueTempo: 172)
        XCTAssertNotNil(heard.grooveStart)
        XCTAssertEqual(heard.grooveEnds, 0)
        XCTAssertEqual(heard.tempo, 172, accuracy: 1)
        XCTAssertLessThan(heard.beatErrors.suffix(300).map(abs).max() ?? 1, 0.04 * 172 / 60)
    }

    func testAShortBreakComesBackAtTheSameTempo() {
        var song = TestSong(seconds: 32)
        song.rock(from: 0, to: 12, tempo: 172)
        song.pad(12, 7, 0.1)
        song.halfTime(from: 19, to: 32, tempo: 172)
        let heard = Listening(song)
        XCTAssertEqual(heard.grooveEnds, 1)
        XCTAssertEqual(heard.tempo, 172, accuracy: 1)
    }

    func testNoBeatNoGroove() {
        var held = TestSong(seconds: 12)
        held.pad(0, 12, 0.15)
        XCTAssertNil(Listening(held).grooveStart)
        var loud = TestSong(seconds: 30)
        loud.wall(0, 30)
        let heard = Listening(loud)
        XCTAssertNil(heard.grooveStart)
        XCTAssertEqual(heard.bursts.count, 0)
    }

    func testAlwaysLoudMusicNeverBursts() {
        var song = TestSong(seconds: 30)
        song.wall(0, 30, 0.15)
        song.ska(from: 0, to: 30, tempo: 180)
        let heard = Listening(song)
        XCTAssertNotNil(heard.grooveStart)
        XCTAssertEqual(heard.bursts.count, 0)
    }

    func testGrooveEndsWhenTheBeatDoes() {
        var song = TestSong(seconds: 20)
        song.ska(from: 0, to: 12, tempo: 180)
        song.pad(12, 8, 0.15)
        let end = Listening(song).grooveEnd ?? 0
        XCTAssertGreaterThan(end, 12.5)
        XCTAssertLessThan(end, 16)
    }

    func testBurstWhenTheBandComesIn() {
        var song = TestSong(seconds: 18)
        song.rock(from: 0, to: 12, tempo: 170, gain: 0.25)
        song.rock(from: 12, to: 18, tempo: 170)
        song.wall(12, 6, 0.1)
        let bursts = Listening(song).bursts
        XCTAssertEqual(bursts.count, 1)
        XCTAssertEqual(bursts.first ?? 0, 12.03, accuracy: 0.08)
    }

    /// A record squeezed flat: every loud moment is equally loud.
    func testBurstWhenTheBandReturnsFromABreak() {
        var song = TestSong(seconds: 30)
        song.rock(from: 0, to: 12, tempo: 172)
        song.wall(0, 12, 0.12)
        song.rock(from: 12, to: 14, tempo: 172, gain: 0.2)
        song.rock(from: 14, to: 30, tempo: 172)
        song.wall(14, 16, 0.12)
        let heard = Listening(song)
        XCTAssertEqual(heard.bursts.count, 1)
        XCTAssertEqual(heard.bursts.first ?? 0, 14.03, accuracy: 0.1)
        // Then it is simply loud again: the passage ends by itself
        XCTAssertGreaterThan(heard.exploding, 1)
        XCTAssertLessThan(heard.exploding, 6)
    }

    /// A steady loud wall, then the whole band stops short and hits on each bar.
    func testBurstWhenTheBandStopsAndHits() {
        func run(deep: [Double]) -> (bursts: [Double], accents: Int) {
            let detector = BurstDetector(stepRate: 100)
            var bursts: [Double] = []
            for i in 0..<3000 {
                let t = Double(i) / 100
                var level = -24 + 0.8 * sin(t * 18), wider = 0.25
                for (n, depth) in deep.enumerated() {
                    let hit = 15 + 1.4 * Double(n)
                    if t >= hit - 0.15, t < hit { level = -24 - depth }
                    if t >= hit, t < hit + 0.9 { level = -23; wider = 0.6 }
                }
                if detector.step(level: level, instant: level, onset: 0.25, wider: wider) { bursts.append(t) }
            }
            return (bursts, detector.accents)
        }
        XCTAssertEqual(run(deep: []).bursts.count, 0)
        XCTAssertEqual(run(deep: [5]).bursts.count, 0)
        let once = run(deep: [11])
        XCTAssertEqual(once.bursts.first ?? 0, 15, accuracy: 0.05)
        let growing = run(deep: [4, 6, 12, 6])
        XCTAssertEqual(growing.bursts.count, 1)
        XCTAssertEqual(growing.bursts.first ?? 0, 16.4, accuracy: 0.05)
        XCTAssertEqual(growing.accents, 2)
    }

    func testAPassageNeverLastsForever() {
        let detector = BurstDetector(stepRate: 100)
        var bursts = 0, exploding = 0
        for i in 0..<4000 {
            // Keeps opening up for half a minute
            let late = i > 1000
            if detector.step(level: late ? -20 : -40, instant: late ? -20 : -40, onset: i == 1001 ? 2 : 0.05, wider: late ? 1 : 0) { bursts += 1 }
            if detector.isExploding { exploding += 1 }
        }
        XCTAssertEqual(bursts, 1)
        XCTAssertEqual(Double(exploding), BurstDetector.longestPassage * 100, accuracy: 20)
    }

    func testBurstAfterASuddenStop() {
        var song = TestSong(seconds: 16)
        let beat = 60.0 / 180
        song.ska(from: 0, to: 30 * beat, tempo: 180)
        song.ska(from: 32 * beat, to: 16, tempo: 180)
        song.snare(32 * beat)
        song.chop(32 * beat)
        let bursts = Listening(song).bursts
        XCTAssertEqual(bursts.count, 1)
        XCTAssertEqual(bursts.first ?? 0, 32 * beat + 0.03, accuracy: 0.08)
    }

    func testBurstsWaitForEachOtherAndForARestart() {
        let detector = BurstDetector(stepRate: 100)
        func run(_ seconds: Double, _ amplitude: Double, hitFirst: Bool = false) -> Int {
            (0..<Int(seconds * 100)).filter { step in
                detector.step(power: amplitude * amplitude, onset: hitFirst && step == 0 ? 2 : 0.05,
                              bands: [Float](repeating: Float(amplitude) / 4, count: 24))
            }.count
        }
        XCTAssertEqual(run(4, 0.05), 0)
        XCTAssertEqual(run(1, 0.3, hitFirst: true), 1)
        XCTAssertEqual(run(1, 0.02), 0)
        XCTAssertEqual(run(1, 0.9, hitFirst: true), 0)  // cooling down
        detector.reset()
        XCTAssertEqual(run(1.5, 0.05), 0)
        XCTAssertEqual(run(1, 0.5, hitFirst: true), 0)  // just restarted
    }

    func testPosesRestAndReturn() {
        XCTAssertEqual(PulseMotion.burstEnvelope(-0.1), 0)
        XCTAssertEqual(PulseMotion.burstEnvelope(0.03), 1, accuracy: 0.01)
        XCTAssertLessThan(abs(PulseMotion.burstEnvelope(0.25)), 0.25)
        XCTAssertEqual(PulseMotion.burstEnvelope(0.6), 0)
        let left = PulseMotion.burst(piece: 0, offset: -1, seed: 1, time: 0.03)
        let right = PulseMotion.burst(piece: 9, offset: 1, seed: 1, time: 0.03)
        XCTAssertEqual(left.x, -0.5, accuracy: 0.01)
        XCTAssertEqual(right.x, 0.5, accuracy: 0.01)
    }

    func testSkankingAlternates() {
        let even = PulseMotion.groove(piece: 0, of: 8, beat: 0.5, offbeat: 1)
        let odd = PulseMotion.groove(piece: 1, of: 8, beat: 0.5, offbeat: 1)
        XCTAssertEqual(even.y, PulseMotion.hop, accuracy: 0.001)
        XCTAssertLessThan(odd.y, PulseMotion.hop / 4)
        XCTAssertGreaterThan(PulseMotion.groove(piece: 1, of: 8, beat: 1.5, offbeat: 1).y, PulseMotion.hop * 0.75)
        XCTAssertEqual(PulseMotion.groove(piece: 0, of: 8, beat: 0.5, offbeat: 0).y, 0, accuracy: 0.001)
    }

    func testFeetLandOnTheOffbeat() {
        for bpm in [95.0, 172, 204] {
            let bps = bpm / 60
            func up(_ seconds: Double, _ piece: Int = 0) -> Double {
                PulseMotion.skank(piece: piece, beat: 100.5 + seconds * bps, beatsPerSecond: bps).y
            }
            // Full height exactly on time, as it shows at the default strength
            XCTAssertEqual(up(0) * 0.6, 0.16, accuracy: 0.002)
            XCTAssertEqual(up(0, 1) * 0.6, -0.05, accuracy: 0.002)
            XCTAssertLessThan(abs(up(-0.031)) * 0.6, 0.03)
            XCTAssertLessThan(abs(up(0.14 / bps + 0.071)) * 0.6, 0.03)
            // The other foot next time
            XCTAssertLessThan(up(1 / bps), 0)
            XCTAssertGreaterThan(up(1 / bps, 1), PulseMotion.chopUp * 0.9)
        }
        // Whatever their manner, all words leave together
        for manner in PulseMotion.manners(count: 20, seed: 9) {
            XCTAssertEqual(PulseMotion.skank(piece: 0, beat: 0.5, beatsPerSecond: 3, manner: manner).y,
                           PulseMotion.chopUp * manner.size * cos(manner.angle), accuracy: 1e-9)
        }
    }

    func testStepsNeverJump() {
        for bps in [1.5, 2.87, 3.4] {
            var last = (PulseMotion.skank(piece: 0, beat: 0, beatsPerSecond: bps).y, PulseMotion.press(beat: 0, beatsPerSecond: bps))
            for i in 1..<4000 {
                let beat = Double(i) / 1000 * bps
                let now = (PulseMotion.skank(piece: 0, beat: beat, beatsPerSecond: bps).y, PulseMotion.press(beat: beat, beatsPerSecond: bps))
                XCTAssertLessThan(abs(now.0 - last.0), 0.03)
                XCTAssertLessThan(abs(now.1 - last.1), 0.06)
                last = now
            }
        }
    }

    func testRepeatsMoveMore() {
        let lines = ["One two", "Something else", "one, two!", "ONE TWO", "one two", "one two", "", ""]
        XCTAssertEqual(PulseMotion.emphasis(of: 0, in: lines), 1)
        XCTAssertEqual(PulseMotion.emphasis(of: 2, in: lines), 1.15, accuracy: 0.001)
        XCTAssertEqual(PulseMotion.emphasis(of: 3, in: lines), 1.3, accuracy: 0.001)
        XCTAssertEqual(PulseMotion.emphasis(of: 5, in: lines), 1.4, accuracy: 0.001)
        XCTAssertEqual(PulseMotion.emphasis(of: 7, in: lines), 1)
        XCTAssertEqual(PulseMotion.emphasis(of: -1, in: lines), 1)
        let words = PulseMotion.emphasis(words: ["go ", "Go, ", "go! ", "now ", "go"])
        for (word, expected) in zip(words, [1, 1.15, 1.3, 1, 1]) { XCTAssertEqual(word, expected, accuracy: 0.001) }
    }

    /// When does the line hold still?
    private func holds(_ song: TestSong) -> [(from: Double, to: Double)] {
        let engine = AudioPulseEngine(sampleRate: TestSong.rate)
        var found: [(from: Double, to: Double)] = []
        for start in stride(from: 0, to: song.samples.count - 480, by: 480) {
            engine.feed(Array(song.samples[start..<(start + 480)]))
            let now = Double(start + 480) / TestSong.rate
            guard engine.frame.isHeld else { continue }
            if let last = found.last, now - last.to < 0.03 { found[found.count - 1].to = now } else { found.append((now, now)) }
        }
        return found
    }

    func testHoldsOnlyWhenTheBandStopsDead() {
        func song(_ finish: (inout TestSong) -> Void) -> TestSong {
            var song = TestSong(seconds: 18)
            song.hiss(0, 10, 0.05)
            song.band(.eighths, from: 0, to: 10, tempo: 172)
            finish(&song)
            return song
        }
        // Stops for most of a second over ringing strings, then comes back
        let back = holds(song { $0.pad(9.5, 1.3, 0.006); $0.hiss(10.8, 7.2, 0.05); $0.band(.eighths, from: 10.8, to: 18, tempo: 172) })
        XCTAssertEqual(back.count, 1)
        if let hold = back.first {
            XCTAssertEqual(hold.from, 10.25, accuracy: 0.2)
            XCTAssertEqual(hold.to, 10.83, accuracy: 0.1)
        }
        // Never comes back: lets go by itself
        for hold in holds(song { $0.pad(9.5, 8.5, 0.006) }) { XCTAssertLessThan(hold.to - 10, 2.4) }
        // A pause is dead silence
        for hold in holds(song { _ in }) { XCTAssertLessThan(hold.to - hold.from, 0.1) }
        // A quiet start, a fade-out and plain drums are no stops
        var quiet = TestSong(seconds: 10)
        quiet.pad(0, 10, 0.05)
        XCTAssertEqual(holds(quiet).count, 0)
        var fading = TestSong(seconds: 16)
        fading.band(.eighths, from: 0, to: 8, tempo: 172)
        for i in 0..<23 {
            fading.band(.eighths, from: 8.02 + Double(i) * 0.3488, to: 8.02 + Double(i + 1) * 0.3488, tempo: 172, gain: pow(0.75, Double(i)))
        }
        XCTAssertEqual(holds(fading).count, 0)
        for style in TestSong.Style.allCases {
            var steady = TestSong(seconds: 10)
            steady.band(style, from: 0, to: 10, tempo: 172)
            XCTAssertEqual(holds(steady).count, 0)
        }
    }

    func testWordsHaveWeight() {
        func check(_ words: [String], _ expected: [Double], japanese: Bool = false, line: UInt = #line) {
            let weights = PulseMotion.weights(words: words, inJapanese: japanese)
            XCTAssertEqual(weights.count, expected.count)
            for (weight, value) in zip(weights, expected) { XCTAssertEqual(weight, value, accuracy: 0.001) }
        }
        check(["夜空", "に", "ギター", "を", "走る"], [1.18, 0.90, (1.08 * 2 + 1) / 3, 0.90, 1.04])
        // A line without kana is Japanese if the song is
        check(["東京", "夜空"], [1.18, 1.18], japanese: true)
        check(["东京", "夜空"], [1.1, 1.1])
        check(["觉得", "你", "的", "好", "吗"], [1.1, 1.1, 0.88, 1.1, 0.88])
        check(["a ", "little ", "LOUD ", "wonderful ", "of ", "I "], [0.88, 1, 1.2, 1.2, 0.88, 1])
        check(["ALL ", "IN ", "CAPITALS"], [1, 1, 1.2])
        check(["don't ", "stop!"], [1, 1.22])
        check(["나는 ", "자전거를 ", "타"], [1, 1.18, 1])
        check(["혼자"], [1])
        check(["🎸", "123 ", "…"], [1, 1, 1])
        XCTAssertEqual(PulseMotion.weights(words: [], inJapanese: false).count, 0)
    }

    func testWordsStayBelowTheTop() {
        for room in [0.0, 3, 14, 40] {
            var last = -10.0
            for wanted in stride(from: -10.0, through: 60, by: 0.5) {
                let lift = PulseMotion.lift(wanted, room: room)
                XCTAssertLessThan(lift, room + 0.001)
                XCTAssertLessThan(last, lift + 0.001)
                if wanted <= room / 2 { XCTAssertEqual(lift, wanted) }
                last = lift
            }
        }
        XCTAssertEqual(PulseMotion.lift(0, room: -2), -2)
        XCTAssertEqual(PulseMotion.lift(20, room: .infinity), 20)
    }

    func testStampLandsHardAndSettles() {
        XCTAssertEqual(PulseMotion.stampHeight(0), 1)
        let path = stride(from: 0, through: 0.5, by: 0.001).map(PulseMotion.stampHeight)
        XCTAssertEqual(path.min()!, -0.1, accuracy: 0.005)
        // Down in an eighth of a second, close to rest by 0.3s
        XCTAssertLessThan(path[130], 0)
        XCTAssertLessThan(path[300...].map(abs).max()!, 0.03)
        for (a, b) in zip(path, path.dropFirst()) { XCTAssertLessThan(abs(a - b), 0.02) }
        for words in [1, 2, 5, 12, 40] {
            let stamp = PulseMotion.Stamp(words: words, lasting: 4)
            XCTAssertLessThan(stamp.stagger * Double(words - 1), 0.2401)
            XCTAssertLessThan(stamp.stagger, 0.0501)
            XCTAssertEqual(PulseMotion.Stamp(words: words, lasting: 1.2).stagger, 0)
        }
        XCTAssertLessThan(PulseMotion.Stamp(words: 9, lasting: 1.6).stagger * 8, 0.17)
    }

    func testStrongMotionStaysWithinItsShare() {
        var budget = StrongMotionBudget()
        var fulls = 0, most = 0.0
        // Small ones every second and a big one every ten, for five minutes
        for step in 0..<30_000 {
            budget.advance(0.01)
            if step % 100 == 50 { _ = budget.take(StrongMotionBudget.smallCost) }
            if step % 1000 == 0, budget.take(StrongMotionBudget.fullCost, isFull: true) { fulls += 1 }
            most = max(most, budget.used)
        }
        XCTAssertLessThan(most, 15.001)
        XCTAssertGreaterThan(most, 11)
        XCTAssertEqual(fulls, 30)
        // A long stop uses it up a frame at a time and then lets go
        var stop = StrongMotionBudget()
        var held = 0
        for _ in 0..<3000 { stop.advance(0.01); if stop.take(0.01) { held += 1 } }
        XCTAssertEqual(Double(held) * 0.01, 12, accuracy: 0.05)
        XCTAssertTrue(stop.take(StrongMotionBudget.fullCost, isFull: true))
        // All is forgotten a minute later
        for _ in 0..<7000 { stop.advance(0.01) }
        XCTAssertEqual(stop.used, 0, accuracy: 0.001)
    }

    func testMomentsOnlyComeLater() {
        var queue = MomentQueue()
        func shown(_ now: Double, bursts: Int, held: Bool = false, delay: Double) -> AudioPulseFrame {
            var frame = AudioPulseFrame.silent
            frame.burstCount = bursts
            frame.isHeld = held
            queue.pass(&frame, now: now, delay: delay)
            return frame
        }
        XCTAssertEqual(shown(0, bursts: 1, delay: 0).burstCount, 1)
        XCTAssertEqual(shown(1, bursts: 2, delay: 0.15).burstCount, 1)
        XCTAssertEqual(shown(1.1, bursts: 2, held: true, delay: 0.15).burstCount, 1)
        let later = shown(1.16, bursts: 2, held: true, delay: 0.15)
        XCTAssertEqual(later.burstCount, 2)
        XCTAssertFalse(later.isHeld)
        XCTAssertTrue(shown(1.26, bursts: 2, held: true, delay: 0.15).isHeld)
        // Moving the slider back does not leave anything stuck
        XCTAssertEqual(shown(2, bursts: 3, delay: 0.15).burstCount, 2)
        XCTAssertEqual(shown(2.01, bursts: 3, delay: 0).burstCount, 3)
    }

    func testTheBeatCanComeEarlyOrLate() {
        for offset in [-0.15, 0, 0.15] {
            var clock = BeatClock(), frame = AudioPulseFrame.silent
            frame.groove = 1
            frame.beatsPerSecond = 3
            for i in 0..<300 {
                frame.beat = Double(i) / 60 * 3
                clock.advance(to: frame, lead: -offset, dt: 1 / 60.0)
            }
            XCTAssertEqual(clock.beat - frame.beat, -offset * 3, accuracy: 0.01)
        }
    }

    func testWordsStayOnTheBeatForAWholeSong() {
        for manner in PulseMotion.manners(count: 20, seed: 5) {
            // Ten minutes at 172 BPM: the swing still peaks within its own small delay
            let peak = stride(from: 1719.5, through: 1720.5, by: 0.01).max {
                PulseMotion.groove(piece: 0, of: 8, beat: $0, offbeat: 0, manner: manner).y
                    < PulseMotion.groove(piece: 0, of: 8, beat: $1, offbeat: 0, manner: manner).y
            }!
            XCTAssertEqual(peak, 1720, accuracy: PulseMotion.phaseSpread * 2 + 0.02)
        }
    }

    func testNothingFlickers() {
        // Glow under a 180 BPM beat: count full swings of more than 10%
        var song = TestSong(seconds: 12)
        song.ska(from: 0, to: 12, tempo: 180)
        let engine = AudioPulseEngine(sampleRate: TestSong.rate)
        var values: [Float] = []
        for start in stride(from: 0, to: song.samples.count - 480, by: 480) {
            engine.feed(Array(song.samples[start..<(start + 480)]))
            values.append(engine.frame.glow)
        }
        let settled = values.dropFirst(300)
        XCTAssertLessThan((settled.max()! - settled.min()!) * Float(PulseMotion.maxGlow), 0.1)
    }
}
