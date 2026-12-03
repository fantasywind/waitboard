import XCTest
@testable import WaitBoardCore

final class SessionTests: LocalizedTestCase {
    let sample = """
    {"state":"blocked","detail":"waiting","tempo":"blocked","inFlight":{"tasks":0,"queued":0,"kinds":["session_cron"]},
     "children":[{"id":"6","href":"https://github.com/Acme/Widget/pull/6","kind":"pr"},
                 {"id":"7","href":"https://github.com/Acme/Widget/pull/6","kind":"pr"},
                 {"id":"index.html","href":"https://claude.ai/artifact/x","kind":"frame","title":"t"}],
     "needs":"pick one","needsAsk":{"id":"ask-1","text":"pick one"},"name":"Widget","cwd":"/tmp/w",
     "createdAt":"2026-11-21T16:49:29.626Z","updatedAt":"2026-12-02T21:13:15.374Z","cliVersion":"2.1.334"}
    """

    func testParsesRealShape() throws {
        let s = try SessionParser.parse(Data(sample.utf8), id: "abc").get()
        XCTAssertEqual(s.phase, .blocked)
        XCTAssertEqual(s.name, "Widget")
        XCTAssertEqual(s.prRefs, [PRRef(repo: repoA, number: 6)], "duplicate PR hrefs collapse; non-PR children are ignored")
        XCTAssertEqual(s.cliVersion, "2.1.334")
    }

    func testUnreadableFormats() {
        XCTAssertEqual(SessionParser.parse(Data("nope".utf8), id: "x"), .failure(.notJSON))
        XCTAssertEqual(SessionParser.parse(Data("[1]".utf8), id: "x"), .failure(.notObject))
        XCTAssertEqual(SessionParser.parse(Data(#"{"status":"working"}"#.utf8), id: "x"), .failure(.missingState))
    }

    func testUnknownStateIsOther() throws {
        XCTAssertEqual(try SessionParser.parse(Data(#"{"state":"hibernating"}"#.utf8), id: "x").get().phase, .other)
    }

    func testPRRef() {
        XCTAssertEqual(PRRef.parse("https://github.com/a/b/pull/12")?.number, 12)
        XCTAssertNil(PRRef.parse("https://github.com/a/b/issues/12"))
        XCTAssertNil(PRRef.parse("https://example.com/a/b/pull/1"))
    }

    func testLoaderReadsDirectory() throws {
        let dir = NSTemporaryDirectory() + "wb-jobs-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for (id, body) in [("a", sample), ("b", #"{"state":"done","name":"B"}"#), ("c", "garbage")] {
            try FileManager.default.createDirectory(atPath: "\(dir)/\(id)", withIntermediateDirectories: true)
            try body.write(toFile: "\(dir)/\(id)/state.json", atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(atPath: "\(dir)/tmp", withIntermediateDirectories: true) // no state.json: ignored
        let r = SessionLoader(jobsDir: dir).load()
        XCTAssertEqual(r.total, 3)
        XCTAssertEqual(r.failures, 1)
        XCTAssertEqual(r.sessions.count, 2)
        XCTAssertFalse(r.formatUnreadable)

        let bad = NSTemporaryDirectory() + "wb-bad-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: bad) }
        try FileManager.default.createDirectory(atPath: "\(bad)/x", withIntermediateDirectories: true)
        try #"{"status":1}"#.write(toFile: "\(bad)/x/state.json", atomically: true, encoding: .utf8)
        XCTAssertTrue(SessionLoader(jobsDir: bad).load().formatUnreadable)
    }
}
