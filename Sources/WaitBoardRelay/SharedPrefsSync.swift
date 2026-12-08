// Keeps this device's copy of the shared preferences (relay DESIGN 8.5, type 6) and the relay's copy in step.
//
// - A local change is sent at once: the fields that changed are laid over what the relay holds and the result goes out with `If-Match`; on `409 version_conflict`
//   the relay's copy is read again and only those fields are laid over it again, so two devices that changed different fields never overwrite each other.
// - The relay's copy is read every `readEvery` seconds (also by the holder) and at once when the socket says it changed. What cannot be opened (not sealed by a
//   trusted owner under the current vault epoch, not stamped, dated in the future) is ignored and the values in use stay; a field that fails its check
//   keeps its old value while the others are applied (`SharedPrefs.sanitized`).
// - Freshness is the order stamp sealed in the body (`prefsRev`, `writtenAt`, sender; see `PrefsStamp`), across all owners. A copy that is not strictly newer than the newest
//   one accepted is ignored, whatever `version` the relay gives it: that one is not signed and only serves the `If-Match` lock. A write carries rev = newest accepted + 1.
// - Joining: the first read decides. A relay that holds none takes this device's values (when they are not just the defaults); one that holds some wins.
// - Only owners write. An agent only reads.
// Every method runs on the host's one serial queue (`tick`) except `localChanged`, which may come from any thread.
import Foundation
import WaitBoardCore

public final class SharedPrefsSync {
    public static let readEvery: TimeInterval = 20
    /// A copy on the relay that cannot be opened is left alone for this long (a rotation seals it again, a device just added becomes trusted); after that a write replaces it.
    public static let unreadableGrace: TimeInterval = 120
    static let maxAttempts = 4

    /// `fresh`: strictly newer than anything accepted before (and now accepted). `known`: valid but not newer (the copy already in use, or an older one the relay brought back).
    private enum Copy { case none, fresh(version: Int, prefs: SharedPrefs), known(version: Int, prefs: SharedPrefs, stamp: PrefsStamp), rejected(version: Int), unreadable(version: Int) }

    /// The body that is sealed: the shared fields and the order stamp, flat.
    private struct Stamped: Codable {
        let prefs: SharedPrefs, prefsRev: UInt64, writtenAt: UInt64
        enum Keys: String, CodingKey { case prefsRev, writtenAt }
        init(prefs: SharedPrefs, prefsRev: UInt64, writtenAt: UInt64) { self.prefs = prefs; self.prefsRev = prefsRev; self.writtenAt = writtenAt }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            prefs = try SharedPrefs(from: decoder); prefsRev = try c.decode(UInt64.self, forKey: .prefsRev); writtenAt = try c.decode(UInt64.self, forKey: .writtenAt)
        }
        func encode(to encoder: Encoder) throws {
            try prefs.encode(to: encoder)
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(prefsRev, forKey: .prefsRev); try c.encode(writtenAt, forKey: .writtenAt)
        }
    }

    private let session: RelaySession
    private let canWrite: Bool
    private let lock = NSLock()
    private var local: SharedPrefs
    private var dirty = Set<SharedPrefs.Field>()
    private var joined = false
    private var relayVersion = 0
    private var lastRead = Date.distantPast
    private var readNow = false
    private var nextWriteTry = Date.distantPast
    private var failures = 0
    private var unreadable: (version: Int, since: Date)?
    private var loggedUnreadable = 0
    private var loggedNotNewer = 0

    /// A new value reached this device from the relay (never for a change that came from this device): the whole value, and the fields another device changed. The host
    /// stores and applies those fields only, so a field the user is changing at that moment is not set back.
    public var onRemote: (SharedPrefs, Set<SharedPrefs.Field>) -> Void = { _, _ in }
    /// One line per notable step: field names and versions, never a value.
    public var log: (String) -> Void = { _ in }

    public init(session: RelaySession, initial: SharedPrefs = SharedPrefs()) {
        self.session = session; local = initial; canWrite = session.config.role == .owner
    }

    public var current: SharedPrefs { lock.lock(); defer { lock.unlock() }; return local }

    /// The host changed one or more shared fields. Fields that did not change are not sent, so a stale copy cannot undo another device.
    public func localChanged(_ new: SharedPrefs) {
        lock.lock(); defer { lock.unlock() }
        let fields = new.changedFields(from: local)
        guard !fields.isEmpty else { return }
        local = new
        guard canWrite else { return }
        dirty.formUnion(fields)
        nextWriteTry = .distantPast
    }

    /// The first read is done (the relay's copy has been taken or found empty).
    public var hasJoined: Bool { lock.lock(); defer { lock.unlock() }; return joined }
    /// A change this device made has not reached the relay yet.
    public var hasUnsentChanges: Bool { lock.lock(); defer { lock.unlock() }; return !dirty.isEmpty }
    /// The version of the relay's copy this device last saw or wrote.
    public var relayVersionSeen: Int { lock.lock(); defer { lock.unlock() }; return relayVersion }

    /// This device's values at the moment it starts syncing, before the first read decides which side wins.
    public func seed(_ p: SharedPrefs) { lock.lock(); if !joined { local = p }; lock.unlock() }

    /// The socket said the relay's copy changed.
    public func hint() { lock.lock(); readNow = true; lock.unlock() }

    public func tick(now: Date = Date()) {
        lock.lock()
        let wantsWrite = canWrite && joined && !dirty.isEmpty && now >= nextWriteTry
        let wantsRead = !joined || readNow || now.timeIntervalSince(lastRead) >= Self.readEvery
        lock.unlock()
        if wantsWrite { write(now: now); return }
        if wantsRead { read(now: now) }
    }

    // MARK: reading

    private func fetch(base: SharedPrefs) throws -> Copy {
        guard let stored = try session.api.sharedPrefs() else { return .none }
        guard let data = Base64URL.decode(stored.prefsEnv) else { return .unreadable(version: stored.version) }
        switch session.openStampedPrefs(RawJSON.self, data) {
        case .ok(let raw, _): return .fresh(version: stored.version, prefs: SharedPrefs.sanitized(raw, onto: base))
        case .notNewer(let raw, let stamp): return .known(version: stored.version, prefs: SharedPrefs.sanitized(raw, onto: base), stamp: stamp)
        case .rejected: return .rejected(version: stored.version)
        case .unreadable: return .unreadable(version: stored.version)
        }
    }

    private func read(now: Date) {
        let mine = current
        let copy: Copy
        do { copy = try fetch(base: mine) } catch { return }
        lock.lock(); lastRead = now; readNow = false; lock.unlock()
        switch copy {
        case .none:
            lock.lock()
            let first = !joined
            joined = true
            if first, canWrite, mine != SharedPrefs() { dirty = mine.changedFields(from: SharedPrefs()); nextWriteTry = .distantPast }
            lock.unlock()
            if first { log("shared preferences: the relay has none, \(canWrite && mine != SharedPrefs() ? "sending this device's" : "using the defaults")") }
        case .unreadable(let version):
            noteUnreadable(version: version, now: now)
        case .rejected(let version):
            // it opened but cannot be taken (no valid stamp, a time in the future, a replayed counter): the values in use stay and the copy is never treated as unreadable,
            // so it cannot lead to this device's values replacing what the relay holds on a timer
            lock.lock()
            unreadable = nil
            joined = true
            relayVersion = version
            let log = loggedNotNewer != version
            loggedNotNewer = version
            lock.unlock()
            if log { self.log("shared preferences version \(version) rejected (no valid order stamp, dated in the future, or a replayed counter); the values in use stay") }
        case .known(let version, _, _):
            // nothing newer than what is in use: the copy is taken as the lock's base, and nothing is applied
            lock.lock()
            unreadable = nil
            joined = true
            relayVersion = version
            let log = loggedNotNewer != version && version != 0
            loggedNotNewer = version
            lock.unlock()
            if log { self.log("shared preferences version \(version) ignored (not newer than the one in use)") }
        case .fresh(let version, let remote):
            lock.lock()
            unreadable = nil
            let first = !joined
            joined = true
            relayVersion = version
            // what this device changed and has not sent yet stays on top of what arrived
            let merged = remote.overlaying(local, fields: dirty)
            let changed = merged.changedFields(from: local)
            local = merged
            lock.unlock()
            if !changed.isEmpty {
                log("shared preferences version \(version) \(first ? "taken from the relay" : "applied") (\(names(changed)))")
                onRemote(merged, changed)
            }
        }
    }

    private func noteUnreadable(version: Int, now: Date) {
        lock.lock(); defer { lock.unlock() }
        if unreadable?.version != version { unreadable = (version, now) }
        if loggedUnreadable != version {
            loggedUnreadable = version
            log("shared preferences version \(version) cannot be opened (not from a trusted owner, or sealed under another vault epoch); the values in use stay")
        }
        // a copy nobody can open (sealed under an epoch no owner carried over) must not block every write for ever
        if !joined, let u = unreadable, now.timeIntervalSince(u.since) >= Self.unreadableGrace { joined = true; relayVersion = version }
    }

    // MARK: writing

    private func write(now: Date) {
        for attempt in 1...Self.maxAttempts {
            lock.lock(); let mine = local, fields = dirty; lock.unlock()
            let copy: Copy
            do { copy = try fetch(base: mine) } catch { return failed(now) }
            let base: SharedPrefs, version: Int
            var holdsBase = false      // the relay's copy is the one `base` was read from
            switch copy {
            case .none: base = mine; version = 0
            case .fresh(let v, let remote): base = remote; version = v; holdsBase = true
            case .known(let v, let remote, let stamp):
                // the copy already in use is built upon; an older one the relay brought back is not (this device's values go on top of what it accepted)
                holdsBase = stamp == session.acceptedPrefsStamp
                base = holdsBase ? remote : mine; version = v
            case .rejected(let v):
                base = mine; version = v        // a copy nobody takes: only a change this device just made replaces it, on top of what it accepted
            case .unreadable(let v):
                noteUnreadable(version: v, now: now)
                lock.lock(); let since = unreadable?.since ?? now; lock.unlock()
                guard now.timeIntervalSince(since) >= Self.unreadableGrace else { return failed(now) }
                base = mine; version = v        // nobody can read it: this device's values replace it
            }
            let merged = base.overlaying(mine, fields: fields)
            if holdsBase, merged == base {
                // the relay already holds these values
                lock.lock(); if self.dirty == fields { dirty = [] }; relayVersion = max(relayVersion, version); lock.unlock()
                finish(merged: merged, previous: mine)
                return
            }
            do {
                let stamp = session.nextPrefsStamp()
                let env = try session.seal(Stamped(prefs: merged, prefsRev: stamp.rev, writtenAt: stamp.at), type: .sharedPrefs, objectId: RelayObjectId.sharedPrefs)
                let next = try session.api.putSharedPrefs(env, ifMatch: version)
                try? session.rememberPrefsStamp(stamp)      // this device's own write is the newest it knows; a failure only means the next read takes it back (nothing changes)
                lock.lock(); relayVersion = next; unreadable = nil; failures = 0; if self.dirty == fields { dirty = [] } else { dirty.subtract(fields) }; lock.unlock()
                log("shared preferences version \(next) sent (\(names(fields)))")
                finish(merged: merged, previous: mine)
                return
            } catch let e as RelayAPIError where e.code == "version_conflict" {
                if attempt == Self.maxAttempts { return failed(now) }      // another device wrote meanwhile: read again and lay these fields over the new copy
            } catch { return failed(now) }
        }
    }

    /// The merged value may carry fields another device changed: hand those to the host.
    private func finish(merged: SharedPrefs, previous: SharedPrefs) {
        lock.lock()
        let stillDirty = dirty
        let now = merged.overlaying(local, fields: stillDirty)
        let changed = now.changedFields(from: local)
        local = now
        lastRead = Date()
        lock.unlock()
        if !changed.isEmpty { onRemote(now, changed) }
    }

    private func failed(_ now: Date) {
        lock.lock(); failures += 1; nextWriteTry = now.addingTimeInterval(min(60, Double(5 * failures))); lock.unlock()
    }

    private func names(_ fields: Set<SharedPrefs.Field>) -> String { fields.map(\.rawValue).sorted().joined(separator: ", ") }
}
