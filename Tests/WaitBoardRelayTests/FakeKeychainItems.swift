import XCTest
import Foundation
@testable import WaitBoardRelay

/// A Keychain in memory with faults: no test here reaches a real Keychain.
final class FakeKeychainItems: KeychainItems {
    private var items: [String: Data] = [:]
    private(set) var writeOrder: [String] = []
    private(set) var calls: [String] = []
    /// Every call fails with this (a locked Keychain, an ssh session).
    var down: Error?
    /// The system would have put up a dialog (a locked keychain, an item whose ACL names another program) and the caller said no UI: every call fails with
    /// `errSecInteractionNotAllowed` and is counted.
    var interactionDenied = false
    private(set) var deniedCalls = 0
    /// The n-th `add` (1-based) fails.
    var failWriteNumber: Int?
    /// Reading this account back returns other bytes than were written.
    var corruptRead: String?
    /// The next n reads fail with `errSecInteractionNotAllowed` (a Keychain that is only briefly away).
    var failNextReads = 0
    /// `add` of this account fails this many more times with `errSecDuplicateItem`'s neighbour (the delete before it went through).
    var failAdd: [String: Int] = [:]
    /// After this many operations that got through, every call fails with `errSecInteractionNotAllowed`: the Keychain goes away in the middle of a migration or a rollback.
    var goesDownAfterOperations: Int?
    /// `delete` fails for every account.
    var failDelete: Error?
    /// `delete` of these accounts fails.
    var failDeleteOf: [String: Error] = [:]
    /// `add` finds the item although the delete said ok: somebody put it back.
    var duplicateOnAdd = false
    /// Accounts that existed before the store ran, made by "somebody else" (the data is theirs, the ACL too).
    private(set) var foreign: Set<String> = []
    private var writes = 0
    private var operations = 0
    private func key(_ s: String, _ a: String) -> String { s + "\u{0}" + a }

    private func gate() throws {
        if interactionDenied { deniedCalls += 1; throw KeychainError.status(-25308) }
        if let down { throw down }
        if let limit = goesDownAfterOperations {
            if operations >= limit { throw KeychainError.status(-25308) }
            operations += 1
        }
    }

    func callsReset() { calls = [] }
    func plant(service: String, account: String, data: Data) { items[key(service, account)] = data; foreign.insert(account) }
    /// What is stored, for a test that wants to look behind the store's back.
    func stored(service: String, account: String) -> Data? { items[key(service, account)] }
    func put(service: String, account: String, data: Data) { items[key(service, account)] = data }

    func read(service: String, account: String) throws -> Data? {
        try gate()
        if failNextReads > 0 { failNextReads -= 1; throw KeychainError.status(-25308) }
        guard let d = items[key(service, account)] else { return nil }
        return account == corruptRead ? d + Data([0]) : d
    }

    func add(service: String, account: String, data: Data) throws {
        try gate()
        calls.append("add:" + account)
        writes += 1
        if writes == failWriteNumber { throw KeychainError.status(-25299) }
        if let n = failAdd[account], n > 0 { failAdd[account] = n - 1; throw KeychainError.status(-25299) }
        if duplicateOnAdd || items[key(service, account)] != nil { throw KeychainError.status(-25299) }
        items[key(service, account)] = data
        foreign.remove(account)
        writeOrder.append(account)
    }

    func update(service: String, account: String, data: Data) throws {
        try gate()
        calls.append("update:" + account)
        guard items[key(service, account)] != nil else { throw KeychainError.status(-25300) }
        items[key(service, account)] = data
    }

    /// Deleting these accounts reports success but removes nothing: only a listing afterwards tells.
    var ignoreDelete: Set<String> = []
    func delete(service: String, account: String) throws {
        try gate()
        calls.append("delete:" + account)
        if let failDelete { throw failDelete }
        if let e = failDeleteOf[account] { throw e }
        if ignoreDelete.contains(account) { return }       // reports success, removes nothing
        items[key(service, account)] = nil
        foreign.remove(account)
    }

    /// Accounts whose ACL names another program although this program made them (a test of the check itself).
    var looseACL: Set<String> = []
    /// Reading an ACL fails with this.
    var failACL: Error?
    private(set) var aclReads: [String] = []
    func isRestrictedToThisProgram(service: String, account: String) throws -> Bool {
        try gate()
        if let failACL { throw failACL }
        aclReads.append(account)
        return !foreign.contains(account) && !looseACL.contains(account)
    }

    /// Listing the accounts fails with this (everything else works).
    var failListing: Error?

    func accounts(service: String) throws -> [String] {
        try gate()
        if let failListing { throw failListing }
        return items.keys.compactMap { $0.hasPrefix(service + "\u{0}") ? String($0.dropFirst(service.count + 1)) : nil }.sorted()
    }
}

