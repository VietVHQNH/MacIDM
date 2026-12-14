import XCTest
@testable import LuotCore

final class HLSTests: XCTestCase {
    let base = URL(string: "https://cdn.example.com/video/index.m3u8")!

    func testMasterPlaylistSortsByBandwidthAndFindsAudio() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="en",DEFAULT=YES,URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="aud"
        360p.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=1280x720,AUDIO="aud"
        /abs/720p.m3u8
        """
        guard case .master(let v) = try HLSPlaylist.parse(text, baseURL: base) else { return XCTFail() }
        XCTAssertEqual(v.map(\.bandwidth), [2_800_000, 800_000])
        XCTAssertEqual(v[0].url.absoluteString, "https://cdn.example.com/abs/720p.m3u8")
        XCTAssertEqual(v[1].url.absoluteString, "https://cdn.example.com/video/360p.m3u8")
        XCTAssertEqual(v[1].codecs, "avc1.4d401e,mp4a.40.2")
        XCTAssertEqual(v[0].audioURL?.absoluteString, "https://cdn.example.com/video/audio/en.m3u8")
    }

    func testMediaPlaylistWithKeyAndSequence() throws {
        let text = """
        #EXTM3U
        #EXT-X-MEDIA-SEQUENCE:7
        #EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x000102030405060708090A0B0C0D0E0F
        #EXTINF:4.0,
        a.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:3.5,
        b.ts
        #EXT-X-ENDLIST
        """
        guard case .media(let m) = try HLSPlaylist.parse(text, baseURL: base) else { return XCTFail() }
        XCTAssertFalse(m.isLive)
        XCTAssertEqual(m.segments.map(\.sequence), [7, 8])
        XCTAssertEqual(m.totalDuration, 7.5, accuracy: 0.001)
        XCTAssertEqual(m.segments[0].key?.uri?.absoluteString, "https://cdn.example.com/video/key.bin")
        XCTAssertEqual(m.segments[0].key?.iv?.count, 16)
        XCTAssertNil(m.segments[1].key)
    }

    func testLiveAndUnsupportedEncryption() throws {
        guard case .media(let live) = try HLSPlaylist.parse("#EXTM3U\n#EXTINF:2,\na.ts", baseURL: base) else { return XCTFail() }
        XCTAssertTrue(live.isLive)
        XCTAssertThrowsError(try HLSPlaylist.parse("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"k\"\n#EXTINF:2,\na.ts", baseURL: base))
        XCTAssertThrowsError(try HLSPlaylist.parse("not a playlist", baseURL: base))
    }

    func testByteRangesAndInitSection() throws {
        let text = """
        #EXTM3U
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:2,
        #EXT-X-BYTERANGE:1000@0
        s.m4s
        #EXTINF:2,
        #EXT-X-BYTERANGE:500
        s.m4s
        #EXT-X-ENDLIST
        """
        guard case .media(let m) = try HLSPlaylist.parse(text, baseURL: base) else { return XCTFail() }
        XCTAssertEqual(m.initSection?.lastPathComponent, "init.mp4")
        XCTAssertEqual(m.segments[1].byteRange?.offset, 1000)
        XCTAssertEqual(m.segments[1].byteRange?.length, 500)
    }

    func testAttributeParserKeepsQuotedCommas() {
        let a = HLSPlaylist.attributes("BANDWIDTH=1,CODECS=\"a,b\",NAME=\"x\"")
        XCTAssertEqual(a["CODECS"], "a,b")
        XCTAssertEqual(a["BANDWIDTH"], "1")
    }

    func testAESKnownVectors() throws {
        // FIPS-197 appendix C.1: one block, no padding.
        let key = (0..<16).map { UInt8($0) }
        let cipher: [UInt8] = [0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a]
        let plain = try AES128.decryptCBC(cipher, key: key, iv: [UInt8](repeating: 0, count: 16), removePadding: false)
        XCTAssertEqual(plain, (0..<16).map { UInt8($0 * 0x11) })
    }

    func testIVFromSequence() {
        let iv = HLSDownloader.ivFromSequence(0x0102)
        XCTAssertEqual(iv.suffix(2), [0x01, 0x02])
        XCTAssertEqual(iv.prefix(14), [UInt8](repeating: 0, count: 14)[...])
    }
}
