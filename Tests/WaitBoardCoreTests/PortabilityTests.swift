import XCTest
@testable import WaitBoardCore

/// Things that differ between platforms and must not drift: the version, the English fallback strings, the data directories.
final class PortabilityTests: XCTestCase {
    private var repoRoot: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    func testVersionConstantMatchesVersionFile() throws {
        let file = try String(contentsOf: repoRoot.appendingPathComponent("VERSION")).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(waitBoardVersion, file)
    }

    func testEnglishFallbackMatchesTheStringsFile() throws {
        let url = repoRoot.appendingPathComponent("Resources/en.lproj/Localizable.strings")
        let dict = try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
        let differing = dict.filter { $0.key != $0.value }
        XCTAssertEqual(Loc.englishFallback, differing)
    }

    func testDataDirectories() {
        let saved = Paths.dataDirOverride
        defer { Paths.dataDirOverride = saved }
        Paths.dataDirOverride = "/tmp/wb-test"
        XCTAssertEqual(Paths.dataDir, "/tmp/wb-test")
        XCTAssertEqual(Paths.logDir, "/tmp/wb-test/logs")
        Paths.dataDirOverride = nil
        #if os(macOS)
        XCTAssertEqual(Paths.dataDir, homeDirectory + "/Library/Application Support/WaitBoard")
        XCTAssertEqual(Paths.logDir, homeDirectory + "/Library/Logs/WaitBoard")
        #endif
    }
}
