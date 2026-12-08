import XCTest
@testable import WaitBoardCore

final class DefaultsTests: XCTestCase {
    func testANormalRunUsesTheStandardDefaultsAndTheOriginalKeychainService() {
        XCTAssertEqual(Defaults.isolation(environment: [:]), "")
        XCTAssertEqual(Defaults.isolation(environment: ["WB_DATA_DIR": ""]), "")
        XCTAssertEqual(Defaults.keychainPrefix(environment: [:]), "")
        XCTAssertTrue(Defaults.suite(environment: [:]) === UserDefaults.standard)
    }

    func testADataDirectoryGetsASuiteAndAKeychainPrefixOfItsOwn() {
        let env = ["WB_DATA_DIR": "/tmp/wb-iso-test-\(UUID().uuidString)"]
        let iso = Defaults.isolation(environment: env)
        XCTAssertTrue(iso.hasPrefix("iso-"))
        XCTAssertEqual(Defaults.isolation(environment: env), iso, "stable for one directory")
        XCTAssertNotEqual(Defaults.isolation(environment: ["WB_DATA_DIR": "/tmp/other"]), iso)
        XCTAssertFalse(Defaults.keychainPrefix(environment: env).isEmpty)
        XCTAssertFalse("\(Defaults.keychainPrefix(environment: env))WaitBoard Relay" == "WaitBoard Relay")
    }

    func testAnIsolatedSuiteNeitherReadsNorWritesTheStandardDefaults() {
        let env = ["WB_DATA_DIR": "/tmp/wb-iso-test-\(UUID().uuidString)"]
        let suite = Defaults.suite(environment: env)
        XCTAssertFalse(suite === UserDefaults.standard)
        let key = "wb-iso-probe-\(UUID().uuidString)"
        UserDefaults.standard.set("standard", forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key); suite.removePersistentDomain(forName: "io.github.fantasywind.waitboard." + Defaults.isolation(environment: env)) }
        XCTAssertNil(suite.string(forKey: key), "the suite does not see the standard values")
        suite.set("isolated", forKey: key)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), "standard", "writing to the suite leaves the standard value alone")
        XCTAssertNil(suite.object(forKey: "relay.syncing"), "the installed app's relay switch is not visible")
    }
}
