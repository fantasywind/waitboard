import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

final class KeychainItemsTests: XCTestCase {
    func testTheKeyStoreOverAKeychainKeepsServicesApart() throws {
        let fake = FakeKeychainItems()
        let a = KeychainKeyStore(service: "a", items: fake), b = KeychainKeyStore(service: "b", items: fake)
        try a.write("x", Data([1]))
        try b.write("y", Data([2]))
        XCTAssertEqual(try a.names(), ["x"])
        XCTAssertEqual(try b.read("y"), Data([2]))
        XCTAssertNil(try a.read("y"))
        try a.write("x", Data([3]))
        XCTAssertEqual(try a.read("x"), Data([3]))
        try a.remove("x")
        XCTAssertEqual(try a.names(), [])
    }

    /// An item another program made first (with an ACL that lets it read) is never reused: it is deleted and made again.
    func testAnItemSomebodyElseCreatedIsReplacedNotUpdated() throws {
        let fake = FakeKeychainItems()
        fake.plant(service: "s", account: "signKey", data: Data([6, 6, 6]))
        let store = KeychainKeyStore(service: "s", items: fake)
        try store.write("signKey", Data([1]))
        XCTAssertFalse(fake.calls.contains("update:signKey"), "never update")
        XCTAssertEqual(fake.calls, ["delete:signKey.staging", "add:signKey.staging", "delete:signKey", "add:signKey", "delete:signKey.staging"], "stage, replace, clean up")
        XCTAssertEqual(try store.names(), ["signKey"], "no staging item is left")
        XCTAssertTrue(fake.foreign.isEmpty, "the foreign item is gone and ours has taken its place")
        XCTAssertEqual(try store.read("signKey"), Data([1]))
    }

    func testALaterWriteOfAnItemThisStoreCreatedUpdatesIt() throws {
        let fake = FakeKeychainItems()
        let store = KeychainKeyStore(service: "s", items: fake)
        try store.write("counter", Data([1]))
        try store.write("counter", Data([2]))
        XCTAssertEqual(fake.calls, ["delete:counter", "add:counter", "update:counter"])
        // a store that did not create it (the next run) replaces it again, through a staging item
        let next = KeychainKeyStore(service: "s", items: fake)
        try next.write("counter", Data([3]))
        XCTAssertFalse(Array(fake.calls.suffix(5)).contains("update:counter"))
        XCTAssertEqual(try next.read("counter"), Data([3]))
    }

    func testAFailedDeleteOrADuplicateOnAddAbortsAndWritesNothing() throws {
        let fake = FakeKeychainItems()
        fake.plant(service: "s", account: "signKey", data: Data([6]))
        let store = KeychainKeyStore(service: "s", items: fake)
        fake.failDelete = KeychainError.status(-25293)
        XCTAssertThrowsError(try store.write("signKey", Data([1])))
        XCTAssertEqual(try store.read("signKey"), Data([6]), "the foreign item was not touched and nothing was added")
        XCTAssertFalse(fake.calls.contains("add:signKey"))
        XCTAssertEqual(try store.names(), ["signKey"], "the staging copy is cleaned up again")
        fake.failDelete = nil
        fake.duplicateOnAdd = true
        XCTAssertThrowsError(try store.write("signKey", Data([1]))) { XCTAssertEqual($0 as? KeychainError, .status(-25299)) }
        XCTAssertFalse(fake.calls.contains("update:signKey"), "a duplicate is not papered over with an update")
    }

    #if canImport(Security)
    /// A background caller never lets the system ask the user: every query it builds says so, the reads, the writes and the listing. A foreground caller does not.
    func testEveryQueryOfABackgroundCallerForbidsTheSystemDialog() {
        let ui = kSecUseAuthenticationUI as String
        let quiet = SecurityKeychainItems(interaction: .never), loud = SecurityKeychainItems(interaction: .allowed)
        XCTAssertEqual(quiet.query("s", "a")[ui] as? String, kSecUseAuthenticationUIFail as String)
        XCTAssertEqual(quiet.listQuery("s")[ui] as? String, kSecUseAuthenticationUIFail as String)
        XCTAssertNil(loud.query("s", "a")[ui])
        XCTAssertNil(loud.listQuery("s")[ui])
        XCTAssertEqual(SecurityKeychainItems().query("s", "a")[ui] as? String, kSecUseAuthenticationUIFail as String, "background is the default")
    }
    #endif

    /// Whatever the system would have asked is "unavailable" (retry later), never "missing" and never a reason to carry on without the Keychain.
    func testADeniedInteractionIsUnavailableAndNeverMissing() {
        for s: Int32 in [-25308, -128] { XCTAssertTrue(KeychainError.status(s).isUnavailable, "\(s)") }
        let fake = FakeKeychainItems()
        fake.interactionDenied = true
        let store = KeychainKeyStore(service: "s", items: fake)
        XCTAssertThrowsError(try store.read("a")) { XCTAssertEqual($0 as? KeychainError, .status(-25308)) }
        XCTAssertThrowsError(try store.write("a", Data([1])))
        XCTAssertThrowsError(try store.names())
        XCTAssertGreaterThanOrEqual(fake.deniedCalls, 3)
    }

    // MARK: replacing an item this store did not create never loses the only copy

    private func plantedStore(old: Data = Data([6])) -> (FakeKeychainItems, KeychainKeyStore) {
        let fake = FakeKeychainItems()
        fake.put(service: "s", account: "vault.current", data: old)
        return (fake, KeychainKeyStore(service: "s", items: fake))
    }

    func testTheNewValueIsStagedAndReadBackBeforeTheOldItemIsDeleted() throws {
        let (fake, store) = plantedStore()
        try store.write("vault.current", Data([7]))
        let calls = fake.calls
        let stagedAt = try XCTUnwrap(calls.firstIndex(of: "add:vault.current.staging")), deletedAt = try XCTUnwrap(calls.firstIndex(of: "delete:vault.current"))
        XCTAssertLessThan(stagedAt, deletedAt, "the new value exists before the old one goes")
        XCTAssertEqual(try store.read("vault.current"), Data([7]))
        XCTAssertEqual(try store.names(), ["vault.current"])
    }

    /// The delete went through and the add of the real item fails: the old value is put back, the staging item is gone, the caller sees the error.
    func testAnAddThatFailsAfterTheDeletePutsTheOldValueBack() throws {
        let (fake, store) = plantedStore()
        fake.failAdd["vault.current"] = 1
        XCTAssertThrowsError(try store.write("vault.current", Data([7]))) { XCTAssertEqual($0 as? KeychainError, .status(-25299)) }
        XCTAssertEqual(try store.read("vault.current"), Data([6]), "the old value is back")
        XCTAssertEqual(try store.names(), ["vault.current"], "no staging item stays behind")
    }

    /// Even the restore fails (the Keychain went away): the staging item is the only copy of the new value, and the next start promotes it.
    func testWhenEvenTheRestoreFailsTheStagingItemIsPromotedAtTheNextStart() throws {
        let (fake, store) = plantedStore()
        fake.failAdd["vault.current"] = 2
        XCTAssertThrowsError(try store.write("vault.current", Data([7])))
        XCTAssertEqual(try store.names(), ["vault.current.staging"], "the formal item is gone, the staged value is what is left")
        let next = KeychainKeyStore(service: "s", items: fake)
        XCTAssertEqual(try next.recoverStaging(), KeychainKeyStore.StagingRecovery(promoted: ["vault.current"], dropped: []))
        XCTAssertEqual(try next.names(), ["vault.current"])
        XCTAssertEqual(try next.read("vault.current"), Data([7]))
        XCTAssertEqual(try next.recoverStaging(), KeychainKeyStore.StagingRecovery(), "nothing left to do")
    }

    func testAStagedCopyThatReadsBackDifferentlyLeavesTheOldItemAlone() throws {
        let (fake, store) = plantedStore()
        fake.corruptRead = "vault.current.staging"
        XCTAssertThrowsError(try store.write("vault.current", Data([7])))
        XCTAssertEqual(try store.read("vault.current"), Data([6]))
        XCTAssertFalse(fake.calls.contains("delete:vault.current"), "the old item was never deleted")
        XCTAssertEqual(try store.names(), ["vault.current"])
    }

    func testADeleteOfTheOldItemThatFailsRemovesTheStagingCopyAndKeepsTheOldValue() throws {
        let (fake, store) = plantedStore()
        fake.failDeleteOf["vault.current"] = KeychainError.status(-25293)
        XCTAssertThrowsError(try store.write("vault.current", Data([7])))
        XCTAssertEqual(fake.stored(service: "s", account: "vault.current"), Data([6]))
        XCTAssertEqual(try store.names(), ["vault.current"])
    }

    func testAKeychainThatDisappearsAfterTheStagingAddKeepsBothCopiesAndTheNextStartDropsTheStagingOne() throws {
        let (fake, store) = plantedStore()
        // operations that get through: read old, delete leftover staging, add staging, read staging back; then the Keychain is gone
        fake.goesDownAfterOperations = 4
        XCTAssertThrowsError(try store.write("vault.current", Data([7])))
        fake.goesDownAfterOperations = nil
        XCTAssertEqual(fake.stored(service: "s", account: "vault.current"), Data([6]), "the old value still stands")
        XCTAssertNotNil(fake.stored(service: "s", account: "vault.current.staging"))
        let next = KeychainKeyStore(service: "s", items: fake)
        XCTAssertEqual(try next.recoverStaging(), KeychainKeyStore.StagingRecovery(promoted: [], dropped: ["vault.current"]))
        XCTAssertEqual(try next.read("vault.current"), Data([6]))
        XCTAssertEqual(try next.names(), ["vault.current"])
    }

    func testATemporaryReadFailureOfTheOldValueWritesNothing() throws {
        let (fake, store) = plantedStore()
        fake.failNextReads = 1
        XCTAssertThrowsError(try store.write("vault.current", Data([7])))
        XCTAssertFalse(fake.calls.contains { $0.hasPrefix("add:") || $0.hasPrefix("delete:") }, "not even a staging item: the old value could not be seen")
        try store.write("vault.current", Data([7]))
        XCTAssertEqual(try store.read("vault.current"), Data([7]))
    }

    func testWhichKeychainStatusesMeanUnavailable() {
        for s: Int32 in [-25308, -25307, -25294, -25291, -25293, -128] { XCTAssertTrue(KeychainError.status(s).isUnavailable, "\(s)") }
        XCTAssertFalse(KeychainError.status(-25300).isUnavailable, "item not found is not unavailable")
        XCTAssertFalse(KeychainError.status(-34018).isUnavailable)
        XCTAssertFalse(KeychainError.refusedInTests.isUnavailable)
    }

    #if canImport(Security)
    /// A process of the test suite never reaches the real Keychain: the real backend refuses before it calls the system.
    func testTheRealKeychainRefusesUnderTest() throws {
        let saved = ProcessInfo.processInfo.environment["WB_TEST"]
        setenv("WB_TEST", "1", 1)
        defer { if let saved { setenv("WB_TEST", saved, 1) } else { unsetenv("WB_TEST") } }
        let real = KeychainKeyStore(service: "wb-test-never-created")
        XCTAssertThrowsError(try real.names()) { XCTAssertEqual($0 as? KeychainError, .refusedInTests) }
        XCTAssertThrowsError(try real.read("a"))
        XCTAssertThrowsError(try real.write("a", Data([1])))
        XCTAssertThrowsError(try real.remove("a"))
    }

    func testTheStandardStoreUsesTheAgentsOwnServiceAndTheFileOnlyEscapeHatch() throws {
        let dir = NSTemporaryDirectory() + "wb-ais-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let saved = ProcessInfo.processInfo.environment["WB_TEST"]
        setenv("WB_TEST", "1", 1)
        defer { if let saved { setenv("WB_TEST", saved, 1) } else { unsetenv("WB_TEST") } }
        // the default store is bound to the Keychain: under test it refuses instead of answering
        let standard = AgentIdentityStore.standard(supportDir: dir, environment: [:], log: { _ in })
        XCTAssertEqual(standard.presence(), .unknown)
        // WB_KEYSTORE=file (end-to-end runs) never asks a Keychain
        let file = AgentIdentityStore.standard(supportDir: dir, environment: ["WB_KEYSTORE": "file"], log: { _ in })
        XCTAssertEqual(file.presence(), .none)
        XCTAssertTrue(try file.open() is FileKeyStore)
        XCTAssertEqual(AgentIdentityStore.service, "com.waitboard.relay.identity")
    }
    #endif
}
