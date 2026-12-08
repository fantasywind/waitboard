import XCTest
@testable import WaitBoardCore

final class DeflateTests: XCTestCase {
    func testRoundTripAndShrinks() throws {
        let text = Data(String(repeating: "{\"repo\":\"acme/widget\",\"status\":\"completed\"}", count: 400).utf8)
        let packed = try Deflate.compress(text)
        XCTAssertLessThan(packed.count, text.count / 5)
        XCTAssertEqual(try Deflate.decompress(packed), text)
    }

    func testEmptyAndIncompressible() throws {
        XCTAssertEqual(try Deflate.decompress(try Deflate.compress(Data())), Data())
        let noise = Data((0..<5000).map { _ in UInt8.random(in: 0...255) })
        XCTAssertEqual(try Deflate.decompress(try Deflate.compress(noise)), noise)
    }

    func testRejectsGarbageAndBombs() throws {
        XCTAssertThrowsError(try Deflate.decompress(Data([0xff, 0xff, 0xff, 0xff, 0x00])))
        let bomb = try Deflate.compress(Data(repeating: 0, count: 2_000_000))
        XCTAssertThrowsError(try Deflate.decompress(bomb, maxSize: 100_000)) { XCTAssertEqual($0 as? Deflate.Failure, .tooLarge) }
    }

    /// A fixed vector so the other platforms and the relay's tests inflate the same bytes.
    func testKnownVector() throws {
        let packed = Data(base64Encoded: "y0jNyclXyECQAA==")!   // raw deflate of "hello hello hello"
        XCTAssertEqual(String(decoding: try Deflate.decompress(packed), as: UTF8.self), "hello hello hello")
    }
}
