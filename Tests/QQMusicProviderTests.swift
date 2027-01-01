import XCTest
@testable import yalyricLib

final class QQMusicProviderTests: XCTestCase {

    private let track = TrackInfo(id: "spotify:track:test", name: "執迷不悔", artist: "王菲", album: "", duration: 273.8)

    private func song(_ name: String, _ artist: String, _ seconds: Int, mid: String) -> [String: Any] {
        ["songname": name, "singer": [["name": artist]], "interval": seconds, "songmid": mid]
    }

    private func payload(lyric: String, trans: String = "") -> Data {
        let encode = { (text: String) in Data(text.utf8).base64EncodedString() }
        return Data(#"{"retcode":0,"lyric":"\#(encode(lyric))","trans":"\#(encode(trans))"}"#.utf8)
    }

    /// `interval` is in seconds; without the conversion both copies miss on duration.
    func testRanksByDurationUsingSecondsUnit() {
        let songs = [song("执迷不悔", "王菲", 999, mid: "DECOY"), song("执迷不悔", "王菲", 273, mid: "RIGHT")]
        XCTAssertEqual(QQMusicProvider.rankedSongMIDs(from: songs, track: track), ["RIGHT", "DECOY"])
    }

    func testRejectsUnrelatedSongs() {
        let songs = [song("演员", "薛之谦", 273, mid: "WRONG")]
        XCTAssertEqual(QQMusicProvider.rankedSongMIDs(from: songs, track: track), [])
    }

    func testParsesLyricsAndTranslation() throws {
        let data = payload(lyric: "[ti:x]\n[00:01.00]line one\n[00:02.00]line two",
                           trans: "[00:01.00]第一行\n[00:02.00]//")
        let lyrics = try XCTUnwrap(QQMusicProvider.parseLyrics(from: data))
        XCTAssertEqual(lyrics.source, .qqmusic)
        XCTAssertTrue(lyrics.isSynced)
        XCTAssertEqual(lyrics.lines.map(\.text), ["line one", "line two"])
        XCTAssertEqual(lyrics.lines[0].translation, "第一行")
        XCTAssertNil(lyrics.lines[1].translation, "the // placeholder is not a translation")
    }

    func testRejectsResponsesWithoutLyrics() {
        XCTAssertNil(QQMusicProvider.parseLyrics(from: Data(#"{"retcode":-1901}"#.utf8)))
        XCTAssertNil(QQMusicProvider.parseLyrics(from: payload(lyric: "no timing here")))
    }
}
