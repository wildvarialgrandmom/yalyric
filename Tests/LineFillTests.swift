import XCTest
@testable import yalyricLib

final class LineFillTests: XCTestCase {
    func testUnitsCountSyllablesNotCharacters() {
        XCTAssertEqual(LineFillPacing.units(in: "夜色，慢慢"), 4)
        XCTAssertEqual(LineFillPacing.units(in: "きょう"), 2)
        XCTAssertEqual(LineFillPacing.units(in: "I keep the light on"), 5)
        XCTAssertEqual(LineFillPacing.units(in: "don't"), 1)
        XCTAssertEqual(LineFillPacing.units(in: "♪ …"), 0)
    }

    func testFillStopsWhenSingingStops() {
        // 10 characters at 0.25s each, then a long break
        let sung = LineFillPacing.sungDuration(text: "一二三四五六七八九十", lineDuration: 12, secondsPerUnit: 0.25)
        XCTAssertEqual(sung, 2.5, accuracy: 0.001)
    }

    func testContinuousLineFillsUntilTheNext() {
        let sung = LineFillPacing.sungDuration(text: "一二三四五六七八九十", lineDuration: 3, secondsPerUnit: 0.25)
        XCTAssertEqual(sung, 2.85, accuracy: 0.001)
    }

    func testBlankLineInABreakShowsDots() {
        let sung = LineFillPacing.sungDuration(text: "", lineDuration: 12, secondsPerUnit: 0.25)
        XCTAssertEqual(sung, 0)
        let fill = LineFill(elapsed: 3, sungDuration: sung, lineDuration: 12)
        XCTAssertEqual(fill.progress, 1)
        XCTAssertNotNil(fill.interludeProgress)
    }

    func testPaceComesFromTheSongAndIgnoresBreaks() {
        let times: [TimeInterval] = [0, 2, 4, 6, 8, 30, 32]
        let lines = times.map { LyricLine(time: $0, text: "一二三四五六七八九十") }
        XCTAssertEqual(LineFillPacing.secondsPerUnit(lines: lines), 0.2, accuracy: 0.001)
    }

    func testInterludeOnlyInLongBreaks() {
        XCTAssertNil(LineFill(elapsed: 3, sungDuration: 2, lineDuration: 5).interludeProgress)
        XCTAssertNil(LineFill(elapsed: 2, sungDuration: 2, lineDuration: 12).interludeProgress)
        XCTAssertNotNil(LineFill(elapsed: 5, sungDuration: 2, lineDuration: 12).interludeProgress)
        XCTAssertNil(LineFill(elapsed: 11.8, sungDuration: 2, lineDuration: 12).interludeProgress)
        XCTAssertNil(LineFill(elapsed: 60, sungDuration: 2, lineDuration: nil).interludeProgress)
    }

    func testDotsLightInOrder() {
        XCTAssertEqual(InterludeDotsView.opacity(dot: 0, progress: 0.34), 1, accuracy: 0.001)
        XCTAssertEqual(InterludeDotsView.opacity(dot: 2, progress: 0.34), InterludeDotsView.restOpacity, accuracy: 0.001)
    }
}
