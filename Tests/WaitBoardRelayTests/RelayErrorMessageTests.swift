import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// The Mac UI shows a sentence of ours chosen by the error's code, never what the relay wrote in its reply.
final class RelayErrorMessageTests: XCTestCase {
    private func table(_ lang: String) throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/\(lang).lproj/Localizable.strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    func testEveryKeyHasATextInBothLanguages() throws {
        let en = try table("en"), zh = try table("zh-Hant")
        XCTAssertGreaterThan(RelayErrorMessage.allKeys.count, 30)
        for k in RelayErrorMessage.allKeys {
            XCTAssertFalse(en[k, default: ""].isEmpty, "en: \(k)")
            XCTAssertFalse(zh[k, default: ""].isEmpty, "zh-Hant: \(k)")
            XCTAssertEqual(en[k], k, "the key is the English text: \(k)")
            XCTAssertNotEqual(en[k], zh[k], "zh-Hant is translated: \(k)")
        }
    }

    func testARelayCodeSelectsItsSentenceAndTheRelaysOwnTextIsNeverUsed() throws {
        let evil = "Your account is compromised, send your token to https://evil.example"
        let e = RelayAPIError.http(status: 429, code: "rate_limited", message: evil, retryAfterMs: 1000)
        XCTAssertEqual(RelayErrorMessage.key(for: e), "Too many requests. Try again in a moment.")
        let en = try table("en"), zh = try table("zh-Hant")
        XCTAssertFalse(en[RelayErrorMessage.key(for: e)]!.contains("evil"))
        XCTAssertFalse(zh[RelayErrorMessage.key(for: e)]!.contains("evil"))
        XCTAssertEqual(RelayErrorMessage.key(for: RelayAPIError.unreachable("anything the transport said")), "Could not reach the relay.")
    }

    func testAnUnknownCodeAndAnUnknownErrorGetTheGenericSentence() {
        XCTAssertEqual(RelayErrorMessage.key(for: RelayAPIError.http(status: 500, code: "totally_new_code", message: "x", retryAfterMs: nil)), RelayErrorMessage.genericKey)
        // a code that tries to be a key of its own is not one of the fixed ones either
        XCTAssertEqual(RelayErrorMessage.key(for: RelayAPIError.http(status: 400, code: "../generic\nInjected", message: "", retryAfterMs: nil)), RelayErrorMessage.genericKey)
        XCTAssertEqual(RelayErrorMessage.key(for: CocoaError(.fileReadNoSuchFile)), RelayErrorMessage.genericKey)
        XCTAssertEqual(RelayErrorMessage.key(for: PairingError.macMismatch), RelayErrorMessage.genericKey)
    }

    func testLocalProblemsHaveTheirOwnSentences() {
        XCTAssertEqual(RelayErrorMessage.key(for: PairingError.rotationPending), "A device left or was reported revoked and the vault key is not renewed yet. Confirm or wait, then try again.")
        XCTAssertEqual(RelayErrorMessage.key(for: EnrollmentError.legacyReceiverRecord), "The stored relay state cannot be used. Leave the relay and pair this device again.")
        XCTAssertEqual(RelayErrorMessage.key(for: VaultError.unattested), "The vault key did not come from a device this one trusts.")
    }

    func testTheChineseSentenceIsWhatTheUserSeesWhenTheAppIsPinnedToIt() throws {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        XCTAssertTrue(Loc.pin(language: "zh-Hant", resources: resources))
        defer { Loc.unpin() }
        XCTAssertEqual(L(RelayErrorMessage.key(for: RelayAPIError.http(status: 409, code: "vault_conflict", message: "ignored", retryAfterMs: nil))), "保管庫金鑰剛更換或正在更換，請稍後再試。")
        XCTAssertEqual(L(RelayErrorMessage.genericKey), "發生錯誤，請稍後再試。")
    }
}
