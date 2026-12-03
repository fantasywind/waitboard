import XCTest
@testable import WaitBoardCore

final class TrainConfigTests: LocalizedTestCase {
    func testParseFillsDefaults() throws {
        let c = try XCTUnwrap(TrainConfig.parse(Data(#"{"memberLabel":"queue","maxMembers":4,"deploy":null}"#.utf8), repo: "Acme/Widget"))
        XCTAssertEqual(c.memberLabel, "queue")
        XCTAssertEqual(c.failedLabel, "train-failed")
        XCTAssertEqual(c.trainTitlePrefix, "train:")
        XCTAssertNil(TrainConfig.parse(Data("not json".utf8), repo: "Acme/Widget"))
    }

    func testFromContentsDecodesBase64WithLineBreaks() throws {
        let b64 = Data(#"{"failedLabel":"bounced"}"#.utf8).base64EncodedString()
        let wrapped = String(b64.prefix(10)) + "\n" + String(b64.dropFirst(10))
        let c = try XCTUnwrap(TrainConfig.fromContents(["content": wrapped, "encoding": "base64"], repo: "Acme/Widget"))
        XCTAssertEqual(c.failedLabel, "bounced")
    }

    func testHandAddedEntryWinsOverDetected() {
        let m = TrainConfig.effective(discovered: [TrainConfig(repo: "Acme/Widget", memberLabel: "file")],
                                      manual: [TrainConfig(repo: "acme/widget", memberLabel: "hand")])
        XCTAssertEqual(m.count, 1)
        XCTAssertEqual(m["acme/widget"]?.memberLabel, "hand")
    }

    func testDefaultPrefsStartWithoutTrains() {
        XCTAssertEqual(Prefs().trainRepos.map(\.repo), [])
    }
}
