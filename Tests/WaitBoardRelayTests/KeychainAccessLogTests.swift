import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// Every Keychain call that may put up a dialog says so in a log first, so a dialog seen on screen can be matched to the process and the call that raised it.
final class KeychainAccessLogTests: XCTestCase {
    private final class Lines { var all: [String] = []; let lock = NSLock(); func add(_ s: String) { lock.lock(); all.append(s); lock.unlock() } }

    func testEveryCallThatMayPromptWritesALineWithProcessServiceAndOperationFirst() throws {
        let fake = FakeKeychainItems()
        let lines = Lines()
        let store = KeychainKeyStore(service: "svc", items: LoggingKeychainItems(fake, process: "waitboard-agent", log: lines.add))
        try store.write("config", Data([1]))
        _ = try store.read("config")
        _ = try store.names()
        try store.remove("config")
        XCTAssertFalse(lines.all.isEmpty)
        for l in lines.all {
            XCTAssertTrue(l.hasPrefix("keychain: waitboard-agent "), l)
            XCTAssertTrue(l.contains("service=svc"), l)
            XCTAssertTrue(l.hasSuffix("(may prompt)"), l)
        }
        for op in ["read", "add", "delete", "list"] { XCTAssertTrue(lines.all.contains { $0.contains(" \(op) ") }, "no line for \(op)") }
        XCTAssertTrue(lines.all.contains("keychain: waitboard-agent list service=svc accounts=* (may prompt)"))
        XCTAssertTrue(lines.all.contains("keychain: waitboard-agent read service=svc account=config (may prompt)"))
    }

    func testTheLineIsWrittenBeforeTheCallIsMade() {
        let fake = FakeKeychainItems()
        fake.down = KeychainError.status(-25308)
        let lines = Lines()
        let items = LoggingKeychainItems(fake, process: "p", log: lines.add)
        XCTAssertThrowsError(try items.read(service: "s", account: "a"))
        XCTAssertEqual(lines.all, ["keychain: p read service=s account=a (may prompt)"], "a call that blocks on a dialog has already been logged")
    }

    #if canImport(Security)
    /// The real store (it refuses under `WB_TEST=1` before it reaches the Keychain): `.allowed` announces itself, `.never` is silent.
    func testOnlyAnAllowedStoreAnnouncesItself() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WB_TEST"] == "1", "needs WB_TEST=1 so that no real Keychain is reached")
        let lines = Lines()
        let saved = KeychainAccessLog.sink
        KeychainAccessLog.sink = lines.add
        defer { KeychainAccessLog.sink = saved }
        _ = try? KeychainKeyStore(service: "quiet", interaction: .never).read("config")
        _ = try? KeychainKeyStore(service: "quiet", interaction: .never).names()
        XCTAssertEqual(lines.all, [], "the background path never logs a may-prompt line because it never prompts")
        _ = try? KeychainKeyStore(service: "loud", interaction: .allowed).read("config")
        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all.first?.contains("read service=loud account=config (may prompt)") ?? false, "\(lines.all)")
    }
    #endif

    /// The set of places that ask for a dialog is fixed: the app's own items, `relay import-keychain` and `relay reset`. A new `.allowed` anywhere else (the `run` path in
    /// particular) fails here and has to be argued for.
    func testOnlyTheKnownCallSitesPassAllowed() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        var hits: [String] = []
        for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (i, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where line.contains("interaction: .allowed") && !line.trimmingCharacters(in: .whitespaces).hasPrefix("///") {
                hits.append(url.lastPathComponent + ":" + String(i + 1))
            }
        }
        let files = hits.map { String($0.split(separator: ":")[0]) }.sorted()
        XCTAssertEqual(files, ["RelayAppGlue.swift", "main.swift", "main.swift"], "\(hits)")
    }
}
