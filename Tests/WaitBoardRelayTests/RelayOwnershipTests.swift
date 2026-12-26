import XCTest
import Foundation
@testable import WaitBoardCore
@testable import WaitBoardRelay

/// A key store whose second read of one item differs from the first: what a copy that did not survive looks like.
private final class FlakyStore: KeyStore {
    let inner = MemoryKeyStore()
    var corrupt: String?
    private var reads: [String: Int] = [:]
    func read(_ name: String) throws -> Data? {
        reads[name, default: 0] += 1
        guard let d = try inner.read(name) else { return nil }
        return name == corrupt && reads[name]! > 1 ? d + Data([0]) : d
    }
    func write(_ name: String, _ data: Data) throws { try inner.write(name, data) }
    func remove(_ name: String) throws { try inner.remove(name) }
    func names() throws -> [String] { try inner.names() }
}

final class RelayOwnershipTests: XCTestCase {
    private var dir = ""

    override func setUp() {
        dir = NSTemporaryDirectory() + "wb-own-" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: dir) }

    private var identityPath: String { RelayPaths.identity(supportDir: dir) }

    private func enrolledSource() throws -> (store: MemoryKeyStore, id: DeviceIdentity) {
        let store = MemoryKeyStore()
        let id = try store.identity()
        try store.write("config", Data("{\"deviceId\":\"x\"}".utf8))
        try store.write("vault.current", u32beBytes(3))
        try store.write("vault.key.3", Data(repeating: 9, count: 32))
        return (store, id)
    }

    // MARK: the lock

    func testOnlyOneProcessOwnsTheRelayAtATime() throws {
        let first = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        XCTAssertTrue(AgentLock.isRelayOwned(supportDir: dir))
        XCTAssertNil(AgentLock.tryAcquireRelayOwner(supportDir: dir), "a second owner must be refused while the first lives")
        first.release()
        XCTAssertFalse(AgentLock.isRelayOwned(supportDir: dir))
        let second = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        XCTAssertNil(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        second.release()
    }

    func testTheOwnerIsFreedWhenItsHolderIsDeallocated() {
        var holder: AgentLock? = AgentLock.tryAcquireRelayOwner(supportDir: dir)
        XCTAssertNotNil(holder)
        XCTAssertNil(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        holder = nil
        XCTAssertNotNil(AgentLock.tryAcquireRelayOwner(supportDir: dir), "the lock goes with the process, nothing stale is left")
    }

    func testOwnerInfoRoundTrip() throws {
        XCTAssertNil(RelayOwnerInfo.read(supportDir: dir))
        try RelayOwnerInfo(owner: .agent, pid: 42, since: Date(timeIntervalSince1970: 1_700_000_000), version: "9.9.9").write(supportDir: dir)
        let read = try XCTUnwrap(RelayOwnerInfo.read(supportDir: dir))
        XCTAssertEqual(read.owner, .agent)
        XCTAssertEqual(read.pid, 42)
        let mode = try FileManager.default.attributesOfItem(atPath: RelayPaths.ownerInfo(supportDir: dir))[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        RelayOwnerInfo.remove(supportDir: dir)
        XCTAssertNil(RelayOwnerInfo.read(supportDir: dir))
    }

    // MARK: migration

    func testMigrationCopiesEverythingAndEmptiesTheSource() throws {
        let (source, id) = try enrolledSource()
        XCTAssertEqual(try RelayMigration.run(from: source, identityPath: identityPath), .migrated(items: 5))
        XCTAssertEqual(try source.names(), [], "no live copy is left in the Keychain")
        let file = FileKeyStore(path: identityPath)
        XCTAssertEqual(try file.loadIdentity()?.deviceId, id.deviceId)
        XCTAssertEqual(try file.read("vault.key.3"), Data(repeating: 9, count: 32))
        XCTAssertEqual(try file.read("vault.current"), u32beBytes(3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityPath + RelayMigration.tempSuffix))
    }

    func testTheIdentityFileIsPrivateAndOutOfBackups() throws {
        let (source, _) = try enrolledSource()
        try RelayMigration.run(from: source, identityPath: identityPath)
        let fileMode = try FileManager.default.attributesOfItem(atPath: identityPath)[.posixPermissions] as? Int
        XCTAssertEqual(fileMode, 0o600)
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        #if canImport(Darwin)
        XCTAssertTrue(RelayMigration.isExcludedFromBackup(identityPath))
        #endif
    }

    #if canImport(Darwin)
    /// Whether the file itself carries the exclusion mark (the resource value also answers true for children of an excluded directory).
    private func carriesExclusionMark(_ path: String) -> Bool {
        getxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    /// What an earlier build left on a folder, planted directly. `URLResourceValues.isExcludedFromBackup = true` sets the attribute and then sets it again a few
    /// milliseconds later, so a test that excludes a path and lifts the exclusion at once would see the attribute come back: that was the flake of this test.
    func plantExclusionMark(_ path: String) {
        let value = Array("test".utf8)
        XCTAssertEqual(setxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", value, value.count, 0, XATTR_NOFOLLOW), 0)
    }
    #endif

    /// `save()` renames a fresh inode over the file; the exclusion flag must survive every write, not only the first one.
    func testTheBackupExclusionSurvivesLaterWrites() throws {
        #if canImport(Darwin)
        let support = dir + "/support"
        let path = support + "/relay-identity.json"
        let store = FileKeyStore(path: path)
        try store.secureDirectory()
        XCTAssertFalse(carriesExclusionMark(support), "the folder also holds history and state: only the key file stays out of backups")
        try store.write("a", Data([1]))
        XCTAssertTrue(carriesExclusionMark(path))
        try store.write("b", Data([2]))
        try store.remove("a")
        XCTAssertTrue(carriesExclusionMark(path))
        XCTAssertFalse(carriesExclusionMark(support))
        // even when nobody called secureDirectory first, a write excludes the file and leaves its directory alone
        let other = dir + "/other"
        let bare = FileKeyStore(path: other + "/id.json")
        try bare.write("a", Data([1]))
        XCTAssertTrue(carriesExclusionMark(other + "/id.json"))
        XCTAssertFalse(carriesExclusionMark(other))
        #endif
    }

    /// An earlier build excluded the whole folder: starting up lifts that from the folder (only), keeps the key file excluded, and leaves neighbours alone.
    func testAFolderExcludedByAnEarlierBuildIsLiftedButTheKeyFileStaysOut() throws {
        #if canImport(Darwin)
        let support = dir + "/old"
        let path = support + "/relay-identity.json"
        let store = FileKeyStore(path: path)
        try store.write("a", Data([1]))
        let neighbour = support + "/history.sqlite"
        FileManager.default.createFile(atPath: neighbour, contents: Data([9]))
        plantExclusionMark(support)           // what the earlier build did
        XCTAssertTrue(carriesExclusionMark(support))
        try store.secureDirectory()
        XCTAssertFalse(carriesExclusionMark(support))
        XCTAssertFalse(carriesExclusionMark(neighbour), "history.sqlite is back in backups")
        XCTAssertFalse(FileKeyStore.isExcludedFromBackup(support), "the guard reads the attribute, not a cached resource value")
        XCTAssertTrue(carriesExclusionMark(path))
        // a folder nobody excluded is not touched, and a mark on some other folder stays
        let elsewhere = dir + "/elsewhere"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        FileKeyStore.excludeFromBackup(elsewhere)
        try store.secureDirectory()
        XCTAssertTrue(carriesExclusionMark(elsewhere))
        #endif
    }

    /// A file an earlier run left (the source is already empty) is out of backups again whenever migration looks at it.
    func testAnIdentityFileFoundAgainIsMarkedExcluded() throws {
        #if canImport(Darwin)
        let file = FileKeyStore(path: identityPath)
        try file.write("config", Data("{}".utf8))
        Thread.sleep(forTimeInterval: 0.2)      // the write marked the file through the resource value API, which applies the mark a second time a few milliseconds later
        FileKeyStore.includeInBackup(identityPath)
        XCTAssertFalse(carriesExclusionMark(identityPath))
        XCTAssertEqual(try RelayMigration.run(from: MemoryKeyStore(), identityPath: identityPath), .alreadyMigrated(cleaned: 0))
        XCTAssertTrue(carriesExclusionMark(identityPath))
        #endif
    }

    func testMigrationOfAnEmptySourceDoesNothing() throws {
        XCTAssertEqual(try RelayMigration.run(from: MemoryKeyStore(), identityPath: identityPath), .nothingToMigrate)
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityPath))
        let notEnrolled = MemoryKeyStore()
        _ = try notEnrolled.identity()         // keys without an enrollment: not a relay to move
        XCTAssertEqual(try RelayMigration.run(from: notEnrolled, identityPath: identityPath), .nothingToMigrate)
        XCTAssertFalse(try notEnrolled.names().isEmpty, "what is not migrated is not deleted")
    }

    func testMigrationRunsTwiceWithoutHarm() throws {
        let (source, id) = try enrolledSource()
        try RelayMigration.run(from: source, identityPath: identityPath)
        XCTAssertEqual(try RelayMigration.run(from: source, identityPath: identityPath), .alreadyMigrated(cleaned: 0))
        XCTAssertEqual(try FileKeyStore(path: identityPath).loadIdentity()?.deviceId, id.deviceId)
    }

    func testACopyThatDoesNotVerifyReplacesNothingAndDeletesNothing() throws {
        let source = FlakyStore()
        _ = try source.identity()
        try source.write("config", Data("{}".utf8))
        source.corrupt = "config"
        XCTAssertThrowsError(try RelayMigration.run(from: source, identityPath: identityPath)) {
            XCTAssertEqual($0 as? RelayMigrationError, .verificationFailed("config"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityPath + RelayMigration.tempSuffix))
        XCTAssertEqual(try source.names().count, 3, "the Keychain still has everything")
    }

    func testAnInterruptedRunIsFinishedByTheNextOne() throws {
        let (source, id) = try enrolledSource()
        // run 1 died after writing a partial staging file, before the rename
        let staging = FileKeyStore(path: identityPath + RelayMigration.tempSuffix)
        try staging.secureDirectory()
        try staging.write("signKey", Data(repeating: 1, count: 32))
        XCTAssertEqual(try RelayMigration.run(from: source, identityPath: identityPath), .migrated(items: 5))
        XCTAssertEqual(try FileKeyStore(path: identityPath).loadIdentity()?.deviceId, id.deviceId, "the stale staging file was not trusted")
    }

    func testLeftoversInTheSourceAfterTheRenameAreRemoved() throws {
        // run 1 died after the rename and before the deletes
        let (source, _) = try enrolledSource()
        try RelayMigration.run(from: source, identityPath: identityPath)
        try source.write("config", Data("{}".utf8))
        try source.write("signKey", Data(repeating: 1, count: 32))
        XCTAssertEqual(try RelayMigration.run(from: source, identityPath: identityPath), .alreadyMigrated(cleaned: 2))
        XCTAssertEqual(try source.names(), [])
    }

    func testAnIdentityFileWithoutEnrollmentIsNeverTrustedOverTheSource() throws {
        let (source, _) = try enrolledSource()
        let file = FileKeyStore(path: identityPath)
        try file.secureDirectory()
        try file.write("signKey", Data(repeating: 1, count: 32))
        XCTAssertThrowsError(try RelayMigration.run(from: source, identityPath: identityPath)) {
            XCTAssertEqual($0 as? RelayMigrationError, .identityFileIncomplete)
        }
        XCTAssertEqual(try source.names().count, 5, "nothing deleted")
    }

    /// An enrollment with `config` and nothing else is "not enrolled" to the old reading (the app's own stores) and an error to a store that must be complete.
    func testAConfigWithoutItsKeysOrItsTrustRecordIsRefusedByACompleteStoreOnly() throws {
        let store = MemoryKeyStore()
        let id = try store.identity()
        let rid = try XCTUnwrap(RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16))))
        try VaultKeyring(store: store).install(VaultWrap.newVaultKey(), epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        try store.write("config", JSONEncoder().encode(RelayConfig(relayURL: "https://relay.example.com", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: .owner)))
        XCTAssertNotNil(try Enrollment.restore(store: store), "an older enrollment has no trust record yet")
        XCTAssertThrowsError(try Enrollment.restore(store: store, requireComplete: true)) { XCTAssertEqual($0 as? EnrollmentError, .incompleteState) }
        XCTAssertEqual(RelayErrorMessage.key(for: EnrollmentError.incompleteState), RelayErrorMessage.localSentences["stored_state"])
        // keys gone: nil for the old reading, an error for a complete store
        try store.remove("signKey")
        XCTAssertNil(try Enrollment.restore(store: store))
        XCTAssertThrowsError(try Enrollment.restore(store: store, requireComplete: true)) { XCTAssertEqual($0 as? EnrollmentError, .incompleteState) }
        // no config at all: never enrolled, whatever the mode
        try store.remove("config")
        XCTAssertNil(try Enrollment.restore(store: store, requireComplete: true))
    }

    func testTheMigratedFileReopensTheSameEnrollment() throws {
        // an enrollment as the 0.5.0 app left it in the Keychain: identity, current vault key, config
        let source = MemoryKeyStore()
        let id = try source.identity()
        let rid = try XCTUnwrap(RelayIdentifier(Base32.encode(Data(repeating: 7, count: 16))))
        let keyring = VaultKeyring(store: source)
        let vaultKey = VaultWrap.newVaultKey()
        try keyring.install(vaultKey, epoch: 4, digest: VaultChain.genesis(relayId: rid.bytes), issuer: id.deviceId)
        let config = RelayConfig(relayURL: "https://relay.example.com", relayId: rid.text, deviceId: id.deviceId, kind: .mac, role: .owner)
        try source.write("config", JSONEncoder().encode(config))
        let before = try XCTUnwrap(try Enrollment.restore(store: source))

        try RelayMigration.run(from: source, identityPath: identityPath)

        let after = try XCTUnwrap(try Enrollment.restore(store: try RelayKeyStoreChoice.fileStore(identityPath: identityPath)))
        XCTAssertEqual(after.config, before.config)
        XCTAssertEqual(after.identity.deviceId, before.identity.deviceId)
        XCTAssertEqual(after.keyring.epoch, 4)
        XCTAssertEqual(after.keyring.currentKey, vaultKey)
        XCTAssertNil(try Enrollment.restore(store: source), "the Keychain no longer holds an enrollment, so an old app cannot start a second runtime")
    }

    // MARK: key store choice

    func testStoreChoiceFollowsTheFile() throws {
        XCTAssertEqual(RelayKeyStoreChoice.kind(identityPath: identityPath, environment: [:]), .keychain)
        XCTAssertEqual(RelayKeyStoreChoice.kind(identityPath: identityPath, environment: ["WB_KEYSTORE": "file"]), .file)
        XCTAssertFalse(RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: identityPath))
        let (source, _) = try enrolledSource()
        try RelayMigration.run(from: source, identityPath: identityPath)
        XCTAssertEqual(RelayKeyStoreChoice.kind(identityPath: identityPath, environment: [:]), .file)
        XCTAssertTrue(RelayKeyStoreChoice.fileHoldsEnrollment(identityPath: identityPath))
    }
}

final class RequestOwnershipTests: XCTestCase {
    func testEveryRequestFileHasOneConsumer() throws {
        let dir = NSTemporaryDirectory() + "wb-own-" + String(UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func app(_ active: Bool) -> [Bool] { let r = RequestOwnership.ofApp(relayActive: active, supportDir: dir); return [r.notices, r.board] }
        XCTAssertEqual(app(false), [true, true], "no background service")
        let poller = try XCTUnwrap(AgentLock.tryAcquire(path: dir + "/agent.lock"))
        XCTAssertEqual(app(false), [true, false], "the service polls: the app only shows notices")
        let owner = try XCTUnwrap(AgentLock.tryAcquireRelayOwner(supportDir: dir))
        XCTAssertEqual(app(false), [false, false], "the service's relay host takes all of them")
        XCTAssertEqual(app(true), [true, true], "the app runs the relay itself")
        owner.release(); poller.release()
    }
}
