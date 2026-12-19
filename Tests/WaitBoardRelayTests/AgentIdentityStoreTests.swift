import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import WaitBoardCore
@testable import WaitBoardRelay

final class AgentIdentityStoreTests: XCTestCase {
    private var dir = ""
    private var fake = FakeKeychainItems()
    private var notices: [String] = []
    private var path: String { RelayPaths.identity(supportDir: dir) }
    private let service = "test.identity"

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-ais-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        fake = FakeKeychainItems(); notices = []
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private func store(keychain: Bool = true) -> AgentIdentityStore {
        AgentIdentityStore(keychain: keychain ? KeychainKeyStore(service: service, items: fake) : nil, identityPath: path, log: { [unowned self] in notices.append($0) })
    }
    private var keychain: KeyStore { KeychainKeyStore(service: service, items: fake) }

    /// What the app's hand over leaves: an enrollment in the identity file.
    @discardableResult
    private func handOverFile() throws -> DeviceIdentity {
        let file = FileKeyStore(path: path)
        try file.secureDirectory()
        let id = try file.identity()
        try file.write("vault.current", Data([0, 0, 0, 3]))
        try file.write("vault.key.3", Data(repeating: 9, count: 32))
        try file.write("config", Data("{\"deviceId\":\"x\"}".utf8))
        return id
    }
    private var fileExists: Bool { FileManager.default.fileExists(atPath: path) }

    // MARK: migration file -> Keychain

    func testTheFileMovesIntoTheKeychainAndIsGone() throws {
        let id = try handOverFile()
        let opened = try store().open()
        XCTAssertTrue(opened is KeychainKeyStore)
        XCTAssertFalse(fileExists, "the plaintext copy is destroyed")
        XCTAssertEqual(try keychain.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertEqual(try keychain.read("vault.key.3"), Data(repeating: 9, count: 32))
        XCTAssertEqual(try keychain.names().sorted(), ["config", "kxKey", "signKey", "vault.current", "vault.key.3"])
        XCTAssertEqual(try opened.read("config"), Data("{\"deviceId\":\"x\"}".utf8))
        XCTAssertTrue(notices.contains { $0.contains("moved") })
    }

    func testTheEnrollmentMarkerIsWrittenLastSoAHalfCopyIsNeverTakenForComplete() throws {
        try handOverFile()
        _ = try store().open()
        XCTAssertEqual(fake.writeOrder.last, "config")
        // the 4th write (of 5) fails: the marker was never written, and what was written is removed again
        try handOverFile()
        let broken = FakeKeychainItems(); broken.failWriteNumber = 4
        let s = AgentIdentityStore(keychain: KeychainKeyStore(service: service, items: broken), identityPath: path, log: { [unowned self] in notices.append($0) })
        XCTAssertTrue(try s.open() is FileKeyStore)
        XCTAssertEqual(try broken.accounts(service: service), [], "no half copy stays behind")
    }

    func testACopyThatReadsBackDifferentlyKeepsTheFileAndTheRelayRunning() throws {
        let id = try handOverFile()
        fake.corruptRead = "vault.key.3"
        let opened = try store().open()
        XCTAssertTrue(opened is FileKeyStore, "the relay carries on with the file")
        XCTAssertTrue(fileExists)
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertEqual(try keychain.names(), [], "the bad copy is removed")
        XCTAssertTrue(notices.contains { $0.contains("could not move") })
        // the next start (the fault is gone) finishes the job
        fake.corruptRead = nil
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertFalse(fileExists)
    }

    func testTheFileFallbackIsReportedForAsLongAsItLasts() throws {
        try handOverFile()
        fake.down = KeychainError.status(-25308)
        let s = store()
        XCTAssertFalse(s.isOnFileFallback)
        XCTAssertTrue(try s.open() is FileKeyStore)
        XCTAssertTrue(s.isOnFileFallback)
        XCTAssertFalse(s.keychainAnswers())
        fake.down = nil
        XCTAssertTrue(s.keychainAnswers())
        XCTAssertTrue(try s.open() is KeychainKeyStore)
        XCTAssertFalse(s.isOnFileFallback, "the move worked")
        // a move that does not verify is a fallback as well, and the file-only mode never is
        try handOverFile(); try? keychain.wipe()
        fake.corruptRead = "vault.key.3"
        let f = store()
        _ = try f.open()
        XCTAssertTrue(f.isOnFileFallback)
        XCTAssertFalse(store(keychain: false).isOnFileFallback)
        let fileMode = store(keychain: false)
        _ = try fileMode.open()
        XCTAssertFalse(fileMode.isOnFileFallback)
    }

    /// `isUnavailable` is what separates "ask again soon" from "waiting will not help".
    func testAKeychainThatRefusesForGoodIsNotRetriedLikeALockedOne() throws {
        let id = try handOverFile()
        fake.down = KeychainError.status(-34018)      // errSecMissingEntitlement: not in the unavailable list
        let s = store()
        let opened = try s.open()
        XCTAssertTrue(opened is FileKeyStore, "the relay still runs on the file")
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertTrue(s.lastFailureWasPermanent)
        XCTAssertFalse(s.isOnFileFallback, "no 30 second polling of a Keychain that will not change its mind")
        XCTAssertTrue(notices.contains { $0.contains("refuses the identity") })
        // locked: the opposite on both counts
        fake.down = KeychainError.status(-25308)
        _ = try s.open()
        XCTAssertFalse(s.lastFailureWasPermanent)
        XCTAssertTrue(s.isOnFileFallback)
        // with no file there is nothing to carry on with: a different error, a different sentence
        try FileManager.default.removeItem(atPath: path)
        fake.down = KeychainError.status(-34018)
        let bare = store()
        XCTAssertThrowsError(try bare.open()) {
            guard case IdentityStoreError.keychainRefused = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(RelayErrorMessage.key(for: $0), RelayErrorMessage.localSentences["identity_keychain_refused"])
        }
        XCTAssertTrue(bare.lastFailureWasPermanent)
        XCTAssertFalse(fileExists, "never a new plaintext file")
    }

    func testAKeychainThatCannotBeUsedKeepsTheFileAndIsRetriedLater() throws {
        let id = try handOverFile()
        fake.down = KeychainError.status(-25308)
        let first = store()
        let opened = try first.open()
        XCTAssertTrue(opened is FileKeyStore)
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertTrue(fileExists)
        XCTAssertEqual(first.presence(), .enrolled, "the file still counts")
        XCTAssertTrue(notices.contains { $0.contains("not available") })
        fake.down = nil
        XCTAssertTrue(try first.open() is KeychainKeyStore, "the same object asks again")
        XCTAssertFalse(fileExists)
    }

    func testNoFileAndNoKeychainIsAnErrorAndNeverANewPlaintextFile() throws {
        fake.down = KeychainError.status(-25308)
        let s = store()
        XCTAssertThrowsError(try s.open()) {
            guard case IdentityStoreError.keychainUnavailable = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(RelayErrorMessage.key(for: $0), RelayErrorMessage.localSentences["keychain_unavailable"])
        }
        XCTAssertFalse(fileExists, "never falls back to writing the keys in the clear")
        XCTAssertEqual(s.presence(), .unknown)
        // retry: the Keychain is back, the same store opens
        fake.down = nil
        let opened = try s.open()
        let id = try opened.identity()
        XCTAssertEqual(try keychain.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertFalse(fileExists)
    }

    func testAFreshMacWritesItsEnrollmentToTheKeychainOnly() throws {
        let s = store()
        XCTAssertEqual(s.presence(), .none)
        let opened = try s.open()
        _ = try opened.identity()
        try opened.write("config", Data("{}".utf8))
        XCTAssertFalse(fileExists)
        XCTAssertEqual(s.presence(), .enrolled)
    }

    // MARK: a move or a rollback that is interrupted

    /// A failed move removes `config` first, so a half removed copy never looks like a complete one, and `config` is not even written before everything else read back fine.
    func testARollbackRemovesConfigFirstAndConfigIsNeverWrittenOnAnUnverifiedCopy() throws {
        try handOverFile()
        fake.corruptRead = "vault.key.3"
        _ = try store().open()
        XCTAssertFalse(fake.writeOrder.contains("config"), "the marker is only written once the rest read back fine")
        let afterLastAdd = Array(fake.calls.suffix(from: (fake.calls.lastIndex { $0.hasPrefix("add:") } ?? 0) + 1))
        XCTAssertEqual(afterLastAdd.first, "delete:config", "the rollback starts with the marker")
        XCTAssertEqual(try keychain.names(), [])
    }

    /// The Keychain goes away while the items are read back and the rollback fails too: items without `config` are left. The next start finishes the move.
    func testAKeychainThatGoesAwayDuringTheMoveAndTheRollbackIsFinishedAtTheNextStart() throws {
        let id = try handOverFile()
        fake.goesDownAfterOperations = 14        // 2 listings, 4 items written (3 operations each), then the read back is cut off
        let opened = try store().open()
        XCTAssertTrue(opened is FileKeyStore, "the relay keeps running on the file")
        XCTAssertTrue(fileExists)
        XCTAssertFalse(try { fake.goesDownAfterOperations = nil; return try keychain.names().contains("config") }(), "a half copy has no config")
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath), "no marker: the identity is still the file's")
        let again = try store().open()
        XCTAssertTrue(again is KeychainKeyStore)
        XCTAssertFalse(fileExists)
        XCTAssertEqual(try again.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertEqual(try keychain.names().sorted(), ["config", "kxKey", "signKey", "vault.current", "vault.key.3"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
    }

    /// `config` made it into the Keychain and then the Keychain went away before the read back: the copy is complete, and the next start destroys the file.
    func testAKeychainThatGoesAwayAfterConfigWasWrittenLeavesACompleteCopy() throws {
        let id = try handOverFile()
        fake.goesDownAfterOperations = 21        // 2 listings, 4 items x 3, 4 reads back, then config x 3: only its read back is cut off
        XCTAssertTrue(try store().open() is FileKeyStore)
        fake.goesDownAfterOperations = nil
        XCTAssertTrue(try keychain.names().contains("config"))
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertFalse(fileExists)
        XCTAssertEqual(try keychain.loadIdentity()?.deviceId, id.deviceId)
    }

    /// A Keychain that has `config` but not everything else, with no marker (the move never finished): the file has the rest and the move is done again.
    func testAnUnfinishedMoveWithAnIncompleteKeychainCopyIsMovedAgain() throws {
        let id = try handOverFile()
        try keychain.write("config", Data("{\"deviceId\":\"x\"}".utf8))
        let opened = try store().open()
        XCTAssertTrue(opened is KeychainKeyStore)
        XCTAssertFalse(fileExists)
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertEqual(try keychain.names().sorted(), ["config", "kxKey", "signKey", "vault.current", "vault.key.3"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }, [])
    }

    /// The move finished (marker) and an item later went missing from the Keychain: a file that turns up is not a different identity, it is kept as it is, not quarantined.
    func testAFileNextToAKeychainCopyThatLacksAnItemIsKeptNotQuarantined() throws {
        try handOverFile()
        _ = try store().open()
        try keychain.remove("vault.key.3")
        let stale = try handOverFile()
        XCTAssertNotEqual(stale.deviceId, try keychain.loadIdentity()?.deviceId)
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertTrue(fileExists, "kept for the next start")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }, [])
        XCTAssertTrue(notices.contains { $0.contains("lacks vault.key.3") })
        XCTAssertNil(try keychain.read("vault.key.3"), "nothing was copied over the Keychain either")
    }

    // MARK: a leftover that cannot be read is not a leftover that differs

    /// The Keychain says no for one read: nothing was compared, so nothing is quarantined and nothing is destroyed; the next start compares and finishes.
    func testALeftoverThatCannotBeComparedBecauseTheKeychainBlinkedIsKeptAndComparedAgain() throws {
        try handOverFile()
        _ = try store().open()
        try handOverFileLike(keychain)          // an identical leftover
        fake.failNextReads = 1
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertTrue(fileExists, "not destroyed: nothing was compared")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }, [], "and not quarantined")
        XCTAssertTrue(notices.contains { $0.contains("could not compare") })
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertFalse(fileExists, "equal after all: destroyed at the next start")
    }

    func testALeftoverFileThatCannotBeParsedIsKeptAndNeverQuarantined() throws {
        try handOverFile()
        _ = try store().open()
        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        _ = try store().open()
        XCTAssertTrue(fileExists)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }, [])
        XCTAssertTrue(notices.contains { $0.contains("could not compare") })
    }

    /// Certainly different content is still set aside.
    func testALeftoverThatReadsBackDifferentlyIsStillQuarantined() throws {
        try handOverFile()
        _ = try store().open()
        _ = try handOverFile()
        _ = try store().open()
        XCTAssertFalse(fileExists)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }.count, 1)
    }

    // MARK: leftovers

    func testALeftoverFileThatMatchesTheKeychainIsDestroyed() throws {
        try handOverFile()
        _ = try store().open()
        try handOverFileLike(keychain)
        XCTAssertTrue(fileExists)
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertFalse(fileExists)
    }

    func testALeftoverFileThatDiffersIsQuarantinedOutOfTheNormalPath() throws {
        try handOverFile()
        _ = try store().open()
        let keychainId = try keychain.loadIdentity()?.deviceId
        let stale = try handOverFile()       // another identity shows up in the file
        XCTAssertNotEqual(stale.deviceId, keychainId)
        let s = store()
        XCTAssertTrue(try s.open() is KeychainKeyStore)
        XCTAssertFalse(fileExists, "the file is not at the path anything reads")
        let moved = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains(".quarantine") }
        XCTAssertEqual(moved.count, 1)
        let q = dir + "/" + moved[0]
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: q)[.posixPermissions] as? Int, 0o600)
        #if canImport(Darwin)
        XCTAssertTrue(FileKeyStore.isExcludedFromBackup(q), "still out of backups")
        #endif
        XCTAssertTrue(notices.contains { $0.contains("was set aside as") })
        // nothing reads it again: the Keychain identity is the one in use, and a lone quarantined file does not make a Mac enrolled
        XCTAssertEqual(try s.open().loadIdentity()?.deviceId, keychainId)
        try keychain.wipe()
        XCTAssertEqual(store().presence(), .none)
        XCTAssertTrue(try store().open() is KeychainKeyStore, "not the quarantined file")
    }

    private func handOverFileLike(_ source: KeyStore) throws {
        let file = FileKeyStore(path: path)
        for n in try source.names() { try file.write(n, try XCTUnwrap(try source.read(n))) }
    }

    func testWhatLeaveLeftBehindIsRemovedWithoutBeingMigrated() throws {
        let file = FileKeyStore(path: path)
        try file.write("a", Data([1]))
        try file.wipe()
        XCTAssertTrue(fileExists)
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertFalse(fileExists)
        XCTAssertEqual(try keychain.names(), [])
    }

    func testAStagingFileOfAnInterruptedHandOverGoesWithTheFile() throws {
        try handOverFile()
        let staging = FileKeyStore(path: path + RelayMigration.tempSuffix)
        try staging.write("signKey", Data(repeating: 1, count: 32))
        _ = try store().open()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + RelayMigration.tempSuffix))
    }

    func testDestroyingAFileOverwritesItsBytesFirst() throws {
        let p = dir + "/secret"
        try Data(repeating: 0xAB, count: 4096).write(to: URL(fileURLWithPath: p))
        let link = dir + "/link"
        XCTAssertEqual(Foundation.link(p, link), 0)           // a second name for the same inode keeps the bytes reachable after unlink
        AgentIdentityStore.overwriteAndRemove(p)
        XCTAssertFalse(FileManager.default.fileExists(atPath: p))
        let left = try Data(contentsOf: URL(fileURLWithPath: link))
        XCTAssertEqual(left.count, 4096)
        XCTAssertTrue(left.allSatisfy { $0 == 0 }, "the old bytes are zeros, not merely unlinked")
    }

    func testAnUnreadableFileIsLeftAloneAndReported() throws {
        try Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        let opened = try store().open()
        XCTAssertTrue(opened is FileKeyStore)
        XCTAssertTrue(fileExists)
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertTrue(notices.contains { $0.contains("cannot be read") })
    }

    func testFileOnlyModeNeverTouchesAKeychain() throws {
        try handOverFile()
        fake.down = KeychainError.status(-25308)
        let s = store(keychain: false)
        XCTAssertEqual(s.presence(), .enrolled)
        XCTAssertTrue(try s.open() is FileKeyStore)
        XCTAssertTrue(fileExists)
    }

    func testStartUpLiftsABackupExclusionAnEarlierBuildSetOnTheFolder() throws {
        #if canImport(Darwin)
        let value = Array("test".utf8)      // planted directly: the resource value API re-applies the mark a few milliseconds later
        XCTAssertEqual(setxattr(dir, "com.apple.metadata:com_apple_backup_excludeItem", value, value.count, 0, XATTR_NOFOLLOW), 0)
        XCTAssertTrue(FileKeyStore.isExcludedFromBackup(dir))
        _ = try store().open()
        XCTAssertFalse(FileKeyStore.isExcludedFromBackup(dir))
        #endif
    }

    // MARK: the marker: once in the Keychain, never back to a file

    private var markerPath: String { path + ".in-keychain" }

    func testTheMarkerIsWrittenWithTheMoveAndForbidsFallingBackToAFile() throws {
        try handOverFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath), "nothing moved yet")
        _ = try store().open()
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: markerPath)[.posixPermissions] as? Int, 0o600)
        XCTAssertFalse(try String(contentsOfFile: markerPath, encoding: .utf8).contains("signKey"), "no secret in the marker")
        // an old file reappears (a restored backup, a stale copy) and the Keychain is locked: an error, not that file
        try handOverFile()
        fake.down = KeychainError.status(-25308)
        let s = store()
        XCTAssertThrowsError(try s.open()) { guard case IdentityStoreError.keychainUnavailable = $0 else { return XCTFail("\($0)") } }
        XCTAssertTrue(fileExists, "not read, not deleted")
        fake.down = nil
        XCTAssertTrue(try s.open() is KeychainKeyStore, "retried when the Keychain is back")
    }

    func testAnExistingKeychainEnrollmentGetsTheMarkerToo() throws {
        try keychain.write("config", Data("{}".utf8))
        _ = try store().open()
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
    }

    func testAFailedMoveWritesNoMarker() throws {
        try handOverFile()
        fake.corruptRead = "vault.key.3"
        _ = try store().open()
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath))
    }

    // MARK: backups

    #if canImport(Darwin)
    private func carriesExclusionMark(_ p: String) -> Bool {
        getxattr(p, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }
    #endif

    func testTheFileThatStaysBehindAFailedMoveIsOutOfBackups() throws {
        #if canImport(Darwin)
        try handOverFile()
        Thread.sleep(forTimeInterval: 0.2)      // see below: the mark of the write above is applied twice
        FileKeyStore.includeInBackup(path)
        XCTAssertFalse(carriesExclusionMark(path))
        fake.corruptRead = "vault.key.3"
        _ = try store().open()
        XCTAssertTrue(carriesExclusionMark(path), "move failed, file stays, file is excluded")
        // and the same while the Keychain is locked
        Thread.sleep(forTimeInterval: 0.2)      // the resource value API sets the mark a second time a few milliseconds later: let it settle before lifting it
        FileKeyStore.includeInBackup(path)
        fake.corruptRead = nil; fake.down = KeychainError.status(-25308)
        _ = try store().open()
        XCTAssertTrue(carriesExclusionMark(path))
        #endif
    }

    // MARK: uninstalling

    /// The cask's zap removes the Keychain items of the agent's service, one `security` call per item, so it loops until none is left.
    func testTheCaskZapRemovesTheAgentsKeychainItems() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let cask = try String(contentsOf: root.appendingPathComponent("Casks/waitboard.rb"), encoding: .utf8)
        let zap = try XCTUnwrap(cask.components(separatedBy: "zap ").last)
        XCTAssertTrue(zap.contains("/usr/bin/security delete-generic-password -s \(AgentIdentityStore.service)"), "the service the agent really uses")
        XCTAssertTrue(zap.contains("while"), "one item per call: it has to loop")
    }

    /// `waitboard daemon uninstall` (which does not link this module) looks for these two files to know that the agent holds the identity.
    func testTheFilesUninstallLooksForAreTheOnesTheStoreWrites() throws {
        XCTAssertEqual(URL(fileURLWithPath: store().markerPath).lastPathComponent, "relay-identity.json.in-keychain")
        XCTAssertEqual(URL(fileURLWithPath: store().pendingDestroyPath).lastPathComponent, "relay-identity.json.pending-destroy")
    }

    // MARK: leaving the relay

    func testLeavingDestroysTheKeychainItemsTheFilesTheQuarantineAndTheMarker() throws {
        try handOverFile()
        _ = try store().open()
        try handOverFile()
        _ = try store().open()                      // quarantined
        try handOverFile()                          // and a fresh hand over file lying around
        try Data("x".utf8).write(to: URL(fileURLWithPath: path + RelayMigration.tempSuffix))
        XCTAssertFalse(try keychain.names().isEmpty)
        XCTAssertTrue(store().destroyAll())
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("relay-identity") }, [], "nothing of the identity is left in the directory")
        XCTAssertEqual(store().presence(), .none)
    }

    func testLeavingRemovesConfigFirstAndMakesTheMarkerTheLastToGo() throws {
        try handOverFile()
        _ = try store().open()
        fake.callsReset()
        XCTAssertTrue(store().destroyAll())
        XCTAssertEqual(fake.calls.first, "delete:config")
        XCTAssertEqual(Set(fake.calls.filter { $0.hasPrefix("delete:") && !$0.hasSuffix(".staging") }.map { String($0.dropFirst(7)) }), ["config", "kxKey", "signKey", "vault.current", "vault.key.3"])
    }

    /// One item that will not go does not stop the others; the marker stays, the pending state is written, and nothing is reported as gone.
    func testAnItemThatWillNotGoDoesNotStopTheRestAndLeavesAPendingRemoval() throws {
        try handOverFile()
        _ = try store().open()
        fake.failDeleteOf["signKey"] = KeychainError.status(-25244)
        let s = store()
        XCTAssertFalse(s.destroyAll())
        XCTAssertEqual(try keychain.names(), ["signKey"], "everything else is gone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath), "the marker stays while an item does")
        XCTAssertTrue(s.destroyPending)
        XCTAssertEqual(s.presence(), .unknown)
        XCTAssertTrue(notices.contains { $0.contains("could not remove the Keychain item signKey") })
    }

    /// The marker goes only when a listing that succeeds says the Keychain is empty: removals that all "worked" while the listing fails prove nothing.
    func testTheMarkerIsKeptWhenTheKeychainCannotBeListedAfterwards() throws {
        try handOverFile()
        _ = try store().open()
        fake.failListing = KeychainError.status(-25308)
        let s = store()
        XCTAssertFalse(s.destroyAll())
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
        XCTAssertTrue(s.destroyPending)
    }

    /// What a leave left behind is never used by the next start, which tries to remove it first.
    func testAPendingRemovalIsRetriedBeforeAnythingIsOpenedAndNothingLeftIsUsed() throws {
        try handOverFile()
        _ = try store().open()
        fake.failDeleteOf["signKey"] = KeychainError.status(-25244)
        XCTAssertFalse(store().destroyAll())
        // the Keychain still holds `signKey`; put the rest back to look like a complete enrollment that must not be adopted
        try keychain.write("config", Data("{}".utf8))
        let s = store()
        XCTAssertThrowsError(try s.open()) {
            guard case IdentityStoreError.leavePending = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(RelayErrorMessage.key(for: $0), RelayErrorMessage.localSentences["identity_leave_pending"])
        }
        XCTAssertEqual(try keychain.names(), ["signKey"], "the retry removed what it could (config first); the stubborn item is still there")
        fake.failDeleteOf = [:]
        let opened = try s.open()          // the retry succeeds, then a fresh Mac
        XCTAssertTrue(opened is KeychainKeyStore)
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertFalse(s.destroyPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath))
        XCTAssertEqual(s.presence(), .none)
    }

    // MARK: a complete enrollment

    /// An enrollment of 0.5.0 has no trust record until a session writes one. The move into the Keychain writes it (config last), so the Keychain copy is complete from the start.
    func testTheMoveGivesAnEnrollmentWithoutATrustRecordTheOneAFirstSessionWouldWrite() throws {
        let file = FileKeyStore(path: path)
        try file.secureDirectory()
        let id = try file.identity()
        let rid = try XCTUnwrap(RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16))))
        try VaultKeyring(store: file).install(VaultWrap.newVaultKey(), epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        try file.write("config", JSONEncoder().encode(RelayConfig(relayURL: "https://relay.example.com", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: .owner)))
        XCTAssertNil(try file.read("trust"))
        let opened = try store().open()
        XCTAssertEqual(fake.writeOrder.last, "config")
        let record = try XCTUnwrap(try TrustRecord.load(from: opened, relayId: rid.text, deviceId: id.deviceId))
        XCTAssertEqual(record.seeds, [id.deviceId: .owner])
        XCTAssertEqual(record.revoked, [])
        XCTAssertNotNil(try Enrollment.restore(store: opened, requireComplete: true))
        // a Keychain enrollment that lost it is never given a new one by open()
        try opened.remove("trust")
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        XCTAssertNil(try keychain.read("trust"))
    }

    // MARK: nothing planted is adopted

    /// The registration never reads what is there: it wipes the store and writes a brand new identity, even over an item somebody planted under one of the names.
    func testARegistrationStartsFromAnEmptyStoreAndNeverReusesAPlantedItem() throws {
        let planted = DeviceIdentity()
        fake.plant(service: service, account: "signKey", data: planted.signKey.rawRepresentation)
        fake.plant(service: service, account: "kxKey", data: planted.kxKey.rawRepresentation)
        fake.plant(service: service, account: "trust", data: Data("{}".utf8))
        let opened = keychain
        let identity = try Enrollment.startFresh(store: opened)
        XCTAssertNotEqual(identity.deviceId, planted.deviceId)
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, identity.deviceId)
        XCTAssertNil(try opened.read("trust"), "everything else that was there is gone")
        XCTAssertTrue(fake.foreign.isEmpty, "the planted items are gone and ours took their place")
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("update:") }, [], "never an update of an item this store did not create")
    }

    func testSettingUpOnAPlantedStoreStartsFromScratchBeforeAnythingElseHappens() throws {
        struct Unreachable: HTTPTransport { func send(_ request: URLRequest) throws -> HTTPReply { throw URLError(.notConnectedToInternet) } }
        let planted = DeviceIdentity()
        fake.plant(service: service, account: "signKey", data: planted.signKey.rawRepresentation)
        fake.plant(service: service, account: "kxKey", data: planted.kxKey.rawRepresentation)
        XCTAssertThrowsError(try Enrollment.setUp(relayURL: "https://relay.example.com", setupSecret: "s", meta: DeviceMeta(name: "n", model: "m"), store: keychain, transport: Unreachable()))
        let now = try XCTUnwrap(try keychain.loadIdentity())
        XCTAssertNotEqual(now.deviceId, planted.deviceId, "the planted key never signs anything")
        XCTAssertTrue(fake.foreign.isEmpty)
    }

    /// An enrollment that this process did not create is used only when its items are readable by this program alone.
    func testAnEnrollmentWhoseItemsAnotherProgramMayReadIsNotAdopted() throws {
        try keychain.write("config", Data("{}".utf8))
        try keychain.write("signKey", Data([1]))
        fake.looseACL = ["signKey"]
        let s = store()
        XCTAssertThrowsError(try s.open()) {
            guard case IdentityStoreError.untrusted(let what) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(what, "signKey")
            XCTAssertEqual(RelayErrorMessage.key(for: $0), RelayErrorMessage.localSentences["identity_untrusted"])
        }
        XCTAssertTrue(notices.contains { $0.contains("readable by another program") })
        XCTAssertEqual(fake.calls.filter { $0.hasPrefix("add:") || $0.hasPrefix("update:") }.count, 2, "nothing was written by the failed open: only the two writes of the test")
    }

    func testAPlantedConfigIsNotAdoptedEither() throws {
        fake.plant(service: service, account: "config", data: Data("{\"deviceId\":\"evil\"}".utf8))
        XCTAssertThrowsError(try store().open()) { guard case IdentityStoreError.untrusted = $0 else { return XCTFail("\($0)") } }
    }

    func testAnEnrollmentThisProcessCreatedIsNotCheckedAgain() throws {
        let k = KeychainKeyStore(service: service, items: fake)
        try k.write("config", Data("{}".utf8))
        fake.looseACL = ["config"]       // would fail the check, but this very store made the item
        XCTAssertEqual(try k.accountsReadableByOthers(among: ["config"]), [])
        XCTAssertEqual(fake.aclReads, [])
    }

    /// Whether the ACL can be read at all is not known: that is "unavailable", never "fine".
    func testAnAclThatCannotBeReadIsUnavailableNotTrusted() throws {
        try keychain.write("config", Data("{}".utf8))
        fake.failACL = KeychainError.status(-25308)
        XCTAssertThrowsError(try store().open()) { guard case IdentityStoreError.keychainUnavailable = $0 else { return XCTFail("\($0)") } }
        fake.failACL = nil
        XCTAssertTrue(try store().open() is KeychainKeyStore)
    }

    // MARK: an interrupted replacement of a Keychain item

    func testStartUpFinishesAnInterruptedReplacement() throws {
        try handOverFile()
        _ = try store().open()
        // crash 1: the staged copy was added and the old item is still there -> the old one stands
        fake.put(service: service, account: "vault.current.staging", data: Data([0, 0, 0, 4]))
        // crash 2: the old item is gone and only the staged copy is left -> it becomes the item
        fake.put(service: service, account: "trust.staging", data: Data("{}".utf8))
        let s = store()
        let opened = try s.open()
        XCTAssertTrue(opened is KeychainKeyStore)
        XCTAssertEqual(try opened.read("vault.current"), Data([0, 0, 0, 3]))
        XCTAssertEqual(try opened.read("trust"), Data("{}".utf8))
        XCTAssertFalse(try keychain.names().contains { $0.hasSuffix(".staging") })
        XCTAssertTrue(notices.contains { $0.contains("interrupted Keychain update") })
    }

    func testAnEnrollmentWhoseMarkerIsOnlyStagedStillCountsAsEnrolled() throws {
        fake.put(service: service, account: "config.staging", data: Data("{}".utf8))
        XCTAssertEqual(store().presence(), .enrolled)
        XCTAssertTrue(store().heldByAgent)
        _ = try store().open()
        XCTAssertEqual(try keychain.read("config"), Data("{}".utf8))
    }

    // MARK: no dialog on a background path

    /// The system refuses to ask (`errSecInteractionNotAllowed`): the same as a locked Keychain. The relay keeps what it has, nothing is written anywhere, and the
    /// app (which only probes) treats the identity as held.
    func testADeniedInteractionIsHandledLikeAnUnavailableKeychain() throws {
        let id = try handOverFile()
        fake.interactionDenied = true
        let opened = try store().open()
        XCTAssertTrue(opened is FileKeyStore, "the file stays in use")
        XCTAssertEqual(try opened.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertTrue(fileExists)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.contains("quarantine") }, [])
        fake.interactionDenied = false
        XCTAssertTrue(try store().open() is KeychainKeyStore)
        // with no file: keychainUnavailable, and the app's probe says "held" through the marker
        let callsBefore = fake.calls.count
        fake.interactionDenied = true
        let s = store()
        XCTAssertThrowsError(try s.open()) { guard case IdentityStoreError.keychainUnavailable = $0 else { return XCTFail("\($0)") } }
        XCTAssertEqual(s.presence(), .unknown)
        XCTAssertEqual(s.keychainPresence(), .unknown)
        XCTAssertTrue(s.heldByAgent)
        XCTAssertEqual(fake.calls.count, callsBefore, "nothing is written while the system would have asked")
    }

    // MARK: destroyAll that only looks complete

    /// Every delete answers "ok" but an item is still there: only the listing afterwards knows. That is not a clean leave.
    func testRemovalsThatReportSuccessButLeaveAnItemAreNotACleanLeave() throws {
        try handOverFile()
        _ = try store().open()
        fake.ignoreDelete = ["vault.key.3"]
        let s = store()
        XCTAssertFalse(s.destroyAll())
        XCTAssertEqual(try keychain.names(), ["vault.key.3"])
        XCTAssertTrue(s.destroyPending, "the pending state is written")
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerPath))
        XCTAssertEqual(s.presence(), .unknown)
        // once the item really goes the retry finishes the leave
        fake.ignoreDelete = []
        XCTAssertTrue(s.retryPendingDestroy())
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertFalse(s.destroyPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerPath))
    }

    // MARK: how a failure is classified

    /// Only an error that waiting can clear is transient: a `KeychainError` outside the unavailable list, an item that is not trusted and an error of any other kind are not.
    func testWhichFailuresAreTransientAndWhichArePermanent() throws {
        struct Strange: Error {}
        try handOverFile()
        let cases: [(Error, Bool)] = [
            (KeychainError.status(-25308), false),      // locked: transient
            (KeychainError.status(-34018), true),       // missing entitlement
            (Strange(), true),                          // not a Keychain error at all: the default branch
        ]
        for (error, permanent) in cases {
            fake.failListing = error
            let s = store()
            _ = try s.open()
            XCTAssertEqual(s.lastFailureWasPermanent, permanent, "\(error)")
            XCTAssertEqual(s.isOnFileFallback, !permanent, "\(error)")
        }
        // an untrusted item is permanent: it does not turn trusted by waiting
        fake.failListing = nil
        try FileManager.default.removeItem(atPath: path)
        try keychain.write("config", Data("{}".utf8))
        fake.looseACL = ["config"]
        let s = store()
        XCTAssertThrowsError(try s.open()) { guard case IdentityStoreError.untrusted = $0 else { return XCTFail("\($0)") } }
        XCTAssertTrue(s.lastFailureWasPermanent)
        XCTAssertFalse(s.isOnFileFallback)
        // and a locked Keychain with no file to fall back on is the transient kind of error
        fake.looseACL = []
        fake.down = KeychainError.status(-25308)
        let locked = store()
        XCTAssertThrowsError(try locked.open()) { guard case IdentityStoreError.keychainUnavailable = $0 else { return XCTFail("\($0)") } }
        XCTAssertFalse(locked.lastFailureWasPermanent)
    }

    /// The sentence the Devices page shows for an item that is not trusted names the way out.
    func testAnUntrustedItemIsReportedWithTheWayOut() {
        let sentence = RelayErrorMessage.localSentences["identity_untrusted"]
        XCTAssertEqual(RelayErrorMessage.key(for: IdentityStoreError.untrusted("config")), sentence)
        XCTAssertTrue(sentence?.contains("waitboard-agent relay reset") == true)
        XCTAssertTrue(RelayErrorMessage.localSentences["identity_leave_pending"]?.contains("waitboard-agent relay reset") == true, "a leave that does not finish names the way out too")
    }

    // MARK: a planted staging item

    /// A staged copy without a real item is promoted: that makes it the identity, so it gets the check every item this process did not create gets.
    func testAPlantedStagingItemIsNotPromoted() throws {
        fake.plant(service: service, account: "config.staging", data: Data("{\"deviceId\":\"evil\"}".utf8))
        let s = store()
        XCTAssertThrowsError(try s.open()) {
            guard case IdentityStoreError.untrusted(let what) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(what, "config.staging")
        }
        XCTAssertNil(try keychain.read("config"), "nothing was promoted")
        XCTAssertTrue(s.lastFailureWasPermanent)
        // the same staged copy made by this program is promoted (the interrupted replacement test above)
    }

    // MARK: a leave that is still being removed

    /// While a leave is pending the app must not start a relay on, hand over or set up an identity: the agent's retry would destroy it. That holds with an empty Keychain too.
    func testWhileALeaveIsPendingTheAppSeesTheIdentityAsHeld() throws {
        try handOverFile()
        _ = try store().open()
        fake.failDeleteOf["signKey"] = KeychainError.status(-25244)
        let s = store()
        XCTAssertFalse(s.destroyAll())
        XCTAssertTrue(s.heldByAgent)
        // everything in the Keychain is gone but a file could not be removed: still pending, still held
        fake.failDeleteOf = [:]
        try keychain.remove("signKey")
        XCTAssertEqual(try keychain.names(), [])
        XCTAssertEqual(s.keychainPresence(), .none)
        XCTAssertTrue(s.destroyPending)
        XCTAssertTrue(s.heldByAgent, "no Keychain items, but the leave is not finished")
        XCTAssertTrue(s.retryPendingDestroy())
        XCTAssertFalse(s.heldByAgent)
    }

    /// `open()` forgets what the last failure said before it waits for a pending leave.
    func testAPendingLeaveIsNotReportedAsAPermanentFailure() throws {
        try handOverFile()
        fake.down = KeychainError.status(-34018)
        let s = store()
        _ = try s.open()
        XCTAssertTrue(s.lastFailureWasPermanent)
        fake.down = nil
        fake.failDeleteOf["config"] = KeychainError.status(-25244)
        try? keychain.write("config", Data("{}".utf8))
        XCTAssertFalse(s.destroyAll())
        XCTAssertThrowsError(try s.open()) { guard case IdentityStoreError.leavePending = $0 else { return XCTFail("\($0)") } }
        XCTAssertFalse(s.lastFailureWasPermanent, "a leave that is being removed is waited for every 30 s")
    }

    // MARK: who holds the identity (the app asks, without reading a key)

    func testHeldByAgentFollowsTheKeychainItemsAndTheMarkerWhenTheKeychainCannotBeAsked() throws {
        XCTAssertFalse(store().heldByAgent)
        try handOverFile()
        XCTAssertFalse(store().heldByAgent, "a hand over file is not held by the agent yet: the app may still fall back to it")
        _ = try store().open()
        XCTAssertTrue(store().heldByAgent)
        fake.down = KeychainError.status(-25308)
        XCTAssertTrue(store().heldByAgent, "unknown plus the marker counts as held")
        try? FileManager.default.removeItem(atPath: markerPath)
        XCTAssertFalse(store().heldByAgent, "unknown with no marker is not held")
        // a pending leave counts, whatever the Keychain says
        try Data("{}".utf8).write(to: URL(fileURLWithPath: store().pendingDestroyPath))
        XCTAssertTrue(store().heldByAgent)
    }

    // MARK: presence and the agent's decision

    func testPresenceFollowsTheFileThenTheKeychain() throws {
        XCTAssertEqual(store().presence(), .none)
        try handOverFile()
        XCTAssertEqual(store().presence(), .enrolled)
        _ = try store().open()
        XCTAssertEqual(store().presence(), .enrolled, "now through the Keychain")
        fake.down = KeychainError.status(-25308)
        XCTAssertEqual(store().presence(), .unknown)
    }

    func testAnUnknownIdentityOnlyRunsTheRelayWhenRelayJSONSaysThereIsOne() {
        typealias I = AgentRelayIntent
        XCTAssertEqual(I.decide(identity: .enrolled, relayJSONSaysRelay: false, enrolledElsewhere: false, noRelay: false), .runRelay)
        XCTAssertEqual(I.decide(identity: .none, relayJSONSaysRelay: true, enrolledElsewhere: false, noRelay: false), .standalone)
        XCTAssertEqual(I.decide(identity: .none, relayJSONSaysRelay: false, enrolledElsewhere: true, noRelay: false), .idleUnmigrated)
        XCTAssertEqual(I.decide(identity: .unknown, relayJSONSaysRelay: false, enrolledElsewhere: false, noRelay: false), .standalone)
        XCTAssertEqual(I.decide(identity: .unknown, relayJSONSaysRelay: true, enrolledElsewhere: false, noRelay: false), .runRelay)
        XCTAssertEqual(I.decide(identity: .enrolled, relayJSONSaysRelay: true, enrolledElsewhere: true, noRelay: true), .standalone)
    }
}
