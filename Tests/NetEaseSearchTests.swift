import XCTest
@testable import yalyricLib

final class NetEaseSearchTests: XCTestCase {

    private let track = TrackInfo(id: "spotify:track:test", name: "執迷不悔", artist: "王菲", album: "", duration: 273.8)

    private func song(_ name: String, _ artist: String, _ ms: Int, id: Int) -> [String: Any] {
        ["name": name, "ar": [["name": artist]], "dt": ms, "id": id]
    }

    func testReadsCloudsearchFields() {
        let songs = [song("执迷不悔", "王菲", 999_000, id: 1), song("执迷不悔", "王菲", 273_000, id: 2)]
        XCTAssertEqual(NetEaseProvider.bestSongID(from: songs, track: track), 2)
    }

    func testRejectsUnrelatedSongs() {
        XCTAssertNil(NetEaseProvider.bestSongID(from: [song("85%", "gnash", 273_000, id: 1)], track: track))
    }

    func testFormEncodingEscapesSeparators() {
        XCTAssertEqual(NetEaseProvider.formEncode("Me & You+1"), "Me%20%26%20You%2B1")
    }

    func testFormEncodingEscapesCJK() {
        XCTAssertEqual(NetEaseProvider.formEncode("晴"), "%E6%99%B4")
    }
}
