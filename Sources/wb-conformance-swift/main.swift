// The Swift driver of the conformance suite (packages/conformance, DESIGN engine 11.3): JSON lines on stdin, JSON lines on stdout. It mirrors
// packages/conformance/drivers/ts.ts command for command and uses the library API; the one exception is `LeaveAttestation.message`,
// which has `package` access (visible to this package only) so the driver also builds in release.
import Crypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import WaitBoardActivity
import WaitBoardCore
import WaitBoardRelay

typealias Obj = [String: Any]
typealias Reply = [String: Any]

// MARK: JSON helpers

func str(_ v: Any?) -> String { v as? String ?? "" }
func int(_ v: Any?, _ d: Int64 = 0) -> Int64 { (v as? NSNumber)?.int64Value ?? d }
func obj(_ v: Any?) -> Obj { v as? Obj ?? [:] }
func arr(_ v: Any?) -> [Any] { v as? [Any] ?? [] }
func strs(_ v: Any?) -> [String] { arr(v).map { String(describing: $0) } }
func optStr(_ v: Any?) -> String? { v as? String }
func hex(_ v: Any?) -> Data {
    let s = str(v)
    guard s.count % 2 == 0 else { return Data() }
    var out = Data(), i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        guard let b = UInt8(s[i..<j], radix: 16) else { return Data() }
        out.append(b); i = j
    }
    return out
}
func b64(_ v: Any?) -> Data { Base64URL.decode(str(v)) ?? Data() }
func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
func json(_ v: Any) -> Data { (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])) ?? Data() }
func decode<T: Decodable>(_ type: T.Type, _ v: Any) throws -> T { try JSONDecoder().decode(T.self, from: json(v)) }
func sorted(_ s: some Sequence<String>) -> [String] { Array(s).sorted() }

/// A write the scripted store refuses (a full or read-only disk); reported as `storeFailure` in every driver.
struct DriverStoreFailure: Error {}

final class FlakyStore: KeyStore {
    private let inner = MemoryKeyStore()
    private let failing: Set<String>
    init(failing: Set<String>) { self.failing = failing }
    func read(_ name: String) throws -> Data? { try inner.read(name) }
    func write(_ name: String, _ data: Data) throws {
        if failing.contains(name) { throw DriverStoreFailure() }
        try inner.write(name, data)
    }
    func remove(_ name: String) throws { try inner.remove(name) }
    func names() throws -> [String] { try inner.names() }
}

func errorName(_ e: Error) -> String {
    switch e {
    case let e as RelayAPIError:
        if case .http(_, let code, _, _) = e { return "api:\(code)" }
        return "unreachable"
    case is DriverStoreFailure: return "storeFailure"
    case is DecodingError: return "malformed"
    case is EnvelopeError, is VaultError, is PairingError, is EnrollmentError:
        return String(describing: e).split(separator: "(").first.map(String.init) ?? String(describing: e)
    default: return "other:\(e)"
    }
}
func fail(_ e: Error) -> Reply { ["ok": false, "error": errorName(e)] }
func invalid() -> Reply { ["ok": false, "error": "invalid"] }
func liveContext(_ a: Obj) -> LiveSealContext { LiveSealContext(target: str(a["target"]), collapseId: str(a["collapseId"]), stage: str(a["stage"])) }

func identity(_ v: Any?) throws -> DeviceIdentity {
    let o = obj(v)
    return DeviceIdentity(signKey: try .init(rawRepresentation: hex(o["signSeed"])), kxKey: try .init(rawRepresentation: hex(o["kxSeed"])))
}

// MARK: probe envelopes (receiver cases need a real header; sealed the same way in both drivers)

func probeHeader(_ h: Obj, now: Int64) throws -> EnvelopeHeader {
    guard let type = ObjectType(rawValue: UInt8(truncatingIfNeeded: int(h["type"]))) else { throw EnvelopeError.unknownType }
    guard let sender = DeviceIdentity.idBytes(of: str(h["sender"])) else { throw EnvelopeError.malformed }
    let data = try Envelope.seal(plaintext: Data(), type: type, vaultEpoch: UInt32(int(h["vaultEpoch"])), vaultKey: Data(count: 32),
                                 leaseEpoch: UInt64(int(h["leaseEpoch"])), seq: UInt64(int(h["seq"])), sender: sender,
                                 createdAt: date(h["createdAt"] == nil ? now : int(h["createdAt"])),
                                 context: EnvelopeContext(relayId: Data(count: 16), objectId: "probe"))
    return try Envelope.parseHeader(data)
}

func headerFields(_ h: EnvelopeHeader) -> Reply {
    ["type": Int(h.type.rawValue), "vaultEpoch": Int(h.vaultEpoch), "leaseEpoch": Int(h.leaseEpoch), "seq": Int(h.seq), "sender": h.senderId, "createdAt": h.createdAt]
}

// MARK: stateless commands

let stateless: [String: (Obj) throws -> Reply] = [
    "base32.decode": { a in Base32.decode(str(a["text"])).map { ["ok": true, "hex": Hex.encode($0)] } ?? invalid() },
    "base32.encode": { a in ["ok": true, "text": Base32.encode(hex(a["hex"]))] },
    // the Live Activity card sealed for one phone's widget (relay DESIGN 7.5)
    "live.aad": { a in (try? LiveSeal.aad(liveContext(a))).map { ["ok": true, "hex": Hex.encode($0)] } ?? invalid() },
    "live.seal": { a in
        do { return ["ok": true, "w": try LiveSeal.sealBytes(hex(a["plaintext"]), key: hex(a["key"]), context: liveContext(a), nonce: hex(a["nonce"]))] }
        catch LiveSealError.tooLarge { return ["ok": false, "error": "payload"] }
        catch { return invalid() }
    },
    "live.open": { a in
        switch LiveSeal.openBytes(str(a["w"]), key: hex(a["key"]), context: liveContext(a)) {
        case .success(let p): return ["ok": true, "plaintext": Hex.encode(p)]
        case .failure: return ["ok": false, "error": "authentication"]
        }
    },
    "base64url.decode": { a in Base64URL.decode(str(a["text"])).map { ["ok": true, "hex": Hex.encode($0)] } ?? invalid() },
    "id.check": { a in DeviceIdentity.isCanonical(str(a["text"])) ? ["ok": true] : invalid() },
    "id.derive": { a in
        let sp = b64(a["signPub"]), kp = b64(a["kxPub"])
        return ["ok": true, "deviceId": DeviceIdentity.deviceId(signPub: sp, kxPub: kp), "fingerprint": DeviceIdentity.fingerprint(signPub: sp, kxPub: kp)]
    },
    "relayId.parse": { a in RelayIdentifier(str(a["text"])).map { ["ok": true, "bytes": Hex.encode($0.bytes)] } ?? invalid() },
    "signing.string": { a in
        let path = RequestSigning.canonicalPath(str(a["path"]))
        return ["ok": true, "path": path, "string": RequestSigning.signedString(method: str(a["method"]), path: path, timestamp: str(a["timestamp"]), nonce: str(a["nonce"]), body: hex(a["body"]))]
    },
    "envelope.seal": { a in
        guard let type = ObjectType(rawValue: UInt8(truncatingIfNeeded: int(a["type"]))) else { return ["ok": false, "error": "unknownType"] }
        guard let sender = DeviceIdentity.idBytes(of: str(a["sender"])) else { return invalid() }
        let data = try Envelope.seal(plaintext: hex(a["plaintext"]), type: type, vaultEpoch: UInt32(int(a["vaultEpoch"])), vaultKey: hex(a["key"]), leaseEpoch: UInt64(int(a["leaseEpoch"])),
                                     seq: UInt64(int(a["seq"])), sender: sender, createdAt: date(int(a["createdAt"])), context: EnvelopeContext(relayId: hex(a["relayId"]), objectId: str(a["objectId"])),
                                     salt: a["salt"] == nil ? nil : hex(a["salt"]), nonce: a["nonce"] == nil ? nil : hex(a["nonce"]))
        return ["ok": true, "hex": Hex.encode(data)]
    },
    "envelope.open": { a in
        let epoch = UInt32(int(a["keyEpoch"])), key = hex(a["key"])
        let o = try Envelope.open(hex(a["data"]), vaultKey: { $0 == epoch ? key : nil }, context: EnvelopeContext(relayId: hex(a["relayId"]), objectId: str(a["objectId"])))
        return headerFields(o.header).merging(["ok": true, "plaintext": Hex.encode(o.plaintext)]) { $1 }
    },
    "vault.digest": { a in
        let d = try VaultChain.digest(relayId: hex(a["relayId"]), epoch: UInt32(int(a["epoch"])), prev: hex(a["prev"]), revoked: optStr(a["revoked"]), revokedSet: strs(a["revokedSet"]))
        return ["ok": true, "hex": Hex.encode(d)]
    },
    "vault.attestation": { a in
        let id = DeviceIdentity.idBytes(of: str(a["recipientId"])) ?? Data()
        return ["ok": true, "hex": Hex.encode(try VaultAttestation.message(relayId: hex(a["relayId"]), epoch: UInt32(int(a["epoch"])), recipientId: id, digest: hex(a["digest"]), wrap: hex(a["wrap"])))]
    },
    "vault.unwrap": { a in
        ["ok": true, "key": Hex.encode(try VaultWrap.unwrap(hex(a["wrap"]), identity: try identity(a["identity"]), relayId: hex(a["relayId"]), epoch: UInt32(int(a["epoch"]))))]
    },
    "pairing.parseLink": { a in
        setenv("WB_ALLOW_HTTP_HOSTS", strs(a["allowHttpHosts"]).joined(separator: ","), 1)
        defer { unsetenv("WB_ALLOW_HTTP_HOSTS") }
        let l = try PairingLink.parse(str(a["text"]))
        return ["ok": true, "relayURL": l.relayURL, "pairingId": l.pairingId, "code": l.code, "approverFingerprint": l.approverFingerprint, "approverRole": l.approverRole.rawValue]
    },
    "pairing.transcript": { a in
        guard let kind = DeviceKind(rawValue: str(a["kind"])) else { return invalid() }
        return ["ok": true, "hex": Hex.encode(PairingTranscript.bytes(pairingId: str(a["pairingId"]), signPub: b64(a["signPub"]), kxPub: b64(a["kxPub"]), kind: kind))]
    },
    "approval.canonical": { a in ["ok": true, "json": try decode(Approval.self, a["approval"] as Any).canonicalJSON] },
    "approval.verify": { a in
        ["ok": true, "valid": try decode(Approval.self, a["approval"] as Any).verify(signature: str(a["sig"]), approverSignPub: b64(a["signPub"]))]
    },
    "pairing.verifyResult": { a in
        let l = obj(a["link"])
        let link = PairingLink(relayURL: str(l["relayURL"]), pairingId: str(l["pairingId"]), code: str(l["code"]), approverFingerprint: str(l["approverFingerprint"]), approverRole: .owner)
        guard let relay = RelayIdentifier(str(a["relayId"])) else { return ["ok": false, "error": "notInitialized"] }
        let r = try PairingClaimant.finish(link: link, identity: try identity(a["identity"]), approval: try decode(Approval.self, a["approval"] as Any), signature: str(a["sig"]),
                                           approverSignPub: b64(a["approverSignPub"]), approverKxPub: b64(a["approverKxPub"]), relayId: relay)
        return ["ok": true, "epoch": Int(r.epoch), "issuer": r.issuer, "key": Hex.encode(r.vaultKey), "digest": Hex.encode(r.digest), "revoked": sorted(r.revoked)]
    },
    "leave.message": { a in
        ["ok": true, "hex": Hex.encode(LeaveAttestation.message(relayId: hex(a["relayId"]), deviceId: DeviceIdentity.idBytes(of: str(a["deviceId"])) ?? Data(), vaultEpoch: UInt32(int(a["epoch"])), timestamp: int(a["ms"])))]
    },
    "leave.verify": { a in
        let l = obj(a["leave"])
        // a UInt32 field cannot hold an epoch outside 0...2^32-1: Swift's Codable refuses such a declaration, so it cannot verify
        guard let epoch = UInt32(exactly: int(l["vaultEpoch"])) else { return ["ok": true, "valid": false] }
        let leave = LeaveDeclaration(vaultEpoch: epoch, timestamp: int(l["timestamp"]), sig: str(l["sig"]))
        return ["ok": true, "valid": LeaveAttestation.verify(leave, deviceId: str(a["deviceId"]), signPub: b64(a["signPub"]), kxPub: b64(a["kxPub"]), relayId: hex(a["relayId"]), now: date(int(a["now"])))]
    },
    "time.plausible": { a in ["ok": true, "plausible": ViewFreshness.plausible(ms: int(a["ms"]), now: date(int(a["now"])))] },
    "time.isFuture": { a in ["ok": true, "future": ViewFreshness.isFuture(createdAtMs: int(a["createdAt"]), now: date(int(a["now"])), offsetMs: int(a["offsetMs"]))] },
    "time.updatedAt": { a in
        let r = ViewFreshness.updatedAt(sealedAtMs: int(a["sealedAt"]), receivedAtMs: int(a["receivedAt"]), alive: (a["alive"] as? Bool) ?? false, offsetMs: int(a["offsetMs"]), now: date(int(a["now"])))
        return ["ok": true, "ms": r.map { Int(($0.timeIntervalSince1970 * 1000).rounded()) } as Any? ?? NSNull()]
    },
    "text.logSafe": { a in ["ok": true, "text": LogSafe.clean(str(a["text"]))] },
]

// MARK: a scripted relay

struct Probe: Codable { var n: Int }

final class ScriptedRelay: RelayAPI {
    var clockOffsetMs: Int64 = 0
    var devicesRaw: Any?
    var wrapsRaw: [String: Any] = [:]
    var handoffs: [String: Data] = [:]
    var script: Obj = [:]

    /// The scripted replies stay raw JSON and are decoded when asked for, so a reply that does not fit reaches the client as a malformed reply.
    func apply(_ relay: Obj) throws {
        if let v = relay["clockOffsetMs"] { clockOffsetMs = int(v) }
        if let d = relay["devices"] { devicesRaw = d }
        if let w = relay["wraps"] { wrapsRaw = obj(w) }
        if let h = relay["handoffs"] { handoffs = obj(h).mapValues { hex($0) } }
    }

    private func malformed<T: Decodable>(_ type: T.Type, _ v: Any) throws -> T {
        do { return try decode(type, v) } catch { throw RelayAPIError.unreachable("malformed reply: \(error)") }
    }

    private let nope: Error = RelayAPIError.unreachable("unscripted")
    private func scripted<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
        let v = obj(script[key])
        if let e = v["error"] as? String {
            if e == "unreachable" { throw RelayAPIError.unreachable("scripted") }
            throw RelayAPIError.http(status: Int(int(v["status"], 409)), code: e, message: "", retryAfterMs: nil)
        }
        return try malformed(type, v)
    }

    func info() throws -> RelayInfo { throw nope }
    func postStatus(_ status: StatusBody) throws -> StatusReply { try scripted("status", StatusReply.self) }
    func acquire() throws -> AcquireReply { try scripted("acquire", AcquireReply.self) }
    func renew(epoch: UInt64, status: StatusBody) throws -> RenewReply { try scripted("renew", RenewReply.self) }
    func release(epoch: UInt64, reason: String, handoffBlobId: String?) throws {}
    func postView(_ view: ViewPost) throws { throw nope }
    func latestView() throws -> LatestView? { throw nope }
    func createHandoff(leaseEpoch: UInt64, size: Int, chunks: Int) throws -> String { throw nope }
    func putHandoffChunk(blobId: String, index: Int, data: Data) throws { throw nope }
    func commitHandoff(blobId: String, sha256: String) throws { throw nope }
    func getHandoff(blobId: String) throws -> Data {
        guard let d = handoffs[blobId] else { throw RelayAPIError.unreachable("no such blob") }
        return d
    }
    func postEvents(leaseEpoch: UInt64, events: [EventPost]) throws -> Int64 { throw nope }
    func events(after cursor: Int64, limit: Int) throws -> (events: [StoredEvent], more: Bool) { throw nope }
    func putMeta(_ metaEnv: String) throws { throw nope }
    func sharedPrefs() throws -> (version: Int, prefsEnv: String)? { throw nope }
    func putSharedPrefs(_ envelope: Data, ifMatch version: Int) throws -> Int { throw nope }
    func putManifest(_ envelope: Data) throws { throw nope }
    func manifests() throws -> [StoredManifest] { throw nope }
    func postWait(id: String, expiresAt: Int64, waitEnv: String) throws -> Int64 { throw nope }
    func deleteWait(id: String) throws { throw nope }
    func waits(after cursor: Int64) throws -> [StoredWait] { throw nope }
    struct DeviceList: Decodable { var vaultEpoch: UInt32; var devices: [DeviceRecord] }
    func devices() throws -> (vaultEpoch: UInt32, devices: [DeviceRecord]) {
        guard let raw = devicesRaw else { throw RelayAPIError.unreachable("no device list") }
        let l = try malformed(DeviceList.self, raw)
        return (l.vaultEpoch, l.devices)
    }
    func vaultWrap(epoch: UInt32?) throws -> VaultWrapReply {
        guard let e = epoch, let w = wrapsRaw[String(e)] else { throw RelayAPIError.http(status: 404, code: "not_found", message: "", retryAfterMs: nil) }
        return try malformed(VaultWrapReply.self, w)
    }
    func rotateVault(_ rotation: VaultRotation) throws { throw nope }
}

// MARK: flow.run

final class Flow {
    let store: FlakyStore
    let relay = ScriptedRelay()
    var now: Int64
    var session: RelaySession!
    let a: Obj

    init(_ a: Obj) throws {
        self.a = a
        store = FlakyStore(failing: Set(strs(a["failWrites"])))
        now = int(a["now"])
        try relay.apply(obj(a["relay"]))
        for (name, value) in obj(a["storeInit"]) { try store.write(name, json(value)) }
        for (name, value) in obj(a["storeInitRaw"]) { try store.write(name, Data(str(value).utf8)) }
        let kr = obj(a["keyring"])
        let ring = VaultKeyring(store: store)
        try ring.install(hex(kr["key"]), epoch: UInt32(int(kr["epoch"])), digest: kr["digest"] is String ? hex(kr["digest"]) : nil, issuer: optStr(kr["issuer"]))
        session = try open(ring)
    }

    func open(_ ring: VaultKeyring) throws -> RelaySession {
        let id = try identity(a["identity"])
        let seeds = Dictionary(uniqueKeysWithValues: obj(a["seeds"]).map { ($0.key, DeviceRole(rawValue: str($0.value)) ?? .agent) })
        let config = RelayConfig(relayURL: "https://relay.example", relayId: str(a["relayId"]), deviceId: id.deviceId, kind: DeviceKind(rawValue: str(a["kind"]).isEmpty ? "agent-vm" : str(a["kind"])) ?? .agentVM,
                                 role: DeviceRole(rawValue: str(a["role"]).isEmpty ? "agent" : str(a["role"])) ?? .agent)
        return try RelaySession(config: config, identity: id, keyring: ring, api: relay, trustedSeeds: seeds, revoked: Set(strs(a["revoked"])), store: store)
    }

    func stored(_ name: String) -> Any {
        guard let d = (try? store.read(name)) ?? nil, let v = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) else { return NSNull() }
        return v
    }

    func snapshot(_ what: [String]) -> Reply {
        let s = session!
        var out: Reply = [:]
        for w in what {
            switch w {
            case "trusted": out[w] = sorted(s.trustedDevices)
            case "owners": out[w] = sorted(s.trustedOwners)
            case "relayFlagged": out[w] = sorted(s.unconfirmedRevocations)
            case "chainRevoked": out[w] = sorted(s.chainRevoked)
            case "epoch": out[w] = Int(s.keyring.epoch)
            case "key": out[w] = s.keyring.currentKey.map { Hex.encode($0) } as Any? ?? NSNull()
            case "digest": out[w] = s.keyring.digest.map { Hex.encode($0) } as Any? ?? NSNull()
            case "issuer": out[w] = s.keyring.issuer as Any? ?? NSNull()
            case "missedRotation": out[w] = s.missedRotation
            case "keyNames": out[w] = ((try? store.names()) ?? []).filter { $0.hasPrefix("vault.key.") }.sorted()
            case "receiverRecord": out[w] = stored("receiver")
            case "trustRecord": out[w] = stored("trust")
            default: break
            }
        }
        return out
    }

    func step(_ s: Obj) -> Reply {
        let op = str(s["op"])
        var result: Reply = ["ok": true]
        do {
            switch op {
            case "acceptView":
                let got = try session.acceptView(Probe.self, data: hex(s["data"]), receivedAt: int(s["receivedAt"]), holder: optStr(s["holder"]), now: date(now))
                result = ["ok": true, "accepted": got != nil, "n": got.map { $0.view.n } as Any? ?? NSNull()]
            case "sealedTime":
                result = ["ok": true, "sealedTime": session.sealedTime(ofView: hex(s["data"]), holder: optStr(s["holder"]), now: date(now)) as Any? ?? NSNull()]
            case "downloadHandoff":
                let ref = HandoffRef(blobId: str(s["blobId"]), size: 0, leaseEpoch: UInt64(int(s["leaseEpoch"])))
                let own = (s["ownLeaseEpoch"] as? NSNumber).map { UInt64($0.int64Value) }
                switch session.downloadHandoff(Probe.self, ref: ref, expectedSender: optStr(s["expectedSender"]), ownLeaseEpoch: own) {
                case .state(let p, _): result = ["ok": true, "result": "state", "n": p.n]
                case .unsupportedSchema: result = ["ok": true, "result": "unsupportedSchema", "n": NSNull()]
                case .unreadable: result = ["ok": true, "result": "unreadable", "n": NSNull()]
                }
            case "openEvent":
                let r = try session.openEvent(Probe.self, id: str(s["id"]), envelope: str(s["envelope"]))
                result = ["ok": true, "accepted": r != nil, "n": r.map { $0.event.n } as Any? ?? NSNull()]
            case "openStampedPrefs":
                let known: PrefsStamp?
                switch session.openStampedPrefs(Probe.self, b64(s["envelope"]), now: date(now)) {
                case .ok(let p, _): known = session.acceptedPrefsStamp; result = ["ok": true, "result": "ok", "n": p.n]
                case .notNewer(let p, _): known = session.acceptedPrefsStamp; result = ["ok": true, "result": "notNewer", "n": p.n]
                case .rejected: known = session.acceptedPrefsStamp; result = ["ok": true, "result": "rejected", "n": NSNull()]
                case .unreadable: known = session.acceptedPrefsStamp; result = ["ok": true, "result": "unreadable", "n": NSNull()]
                }
                result["rev"] = known.map { Int($0.rev) } as Any? ?? NSNull(); result["epoch"] = known.map { Int($0.epoch) } as Any? ?? NSNull(); result["sender"] = known?.sender as Any? ?? NSNull()
            case "refreshVault": try session.refreshVaultKey()
            case "updateTrust": try session.updateTrust(try relay.devices().devices)
            case "markRevoked": try session.markRevoked(all: strs(s["ids"]))
            case "check":
                let trusted: Set<String> = (s["trusted"] as? String) == "session" ? session.trustedDevices : Set(strs(s["trusted"]))
                try session.receiver.check(try probeHeader(obj(s["header"]), now: now), holder: optStr(s["holder"]), trusted: trusted, currentEpoch: (s["epoch"] as? NSNumber).map { UInt32($0.int64Value) })
            case "applied": try session.receiver.applied(try probeHeader(obj(s["header"]), now: now))
            case "acceptNotOlder":
                try session.receiver.acceptNotOlder(try probeHeader(obj(s["header"]), now: now), currentEpoch: (s["epoch"] as? NSNumber).map { UInt32($0.int64Value) }, now: date(now))
            case "setNow": now = int(s["now"])
            case "setRelay": try relay.apply(obj(s["relay"]))
            case "restart": session = try open(VaultKeyring(store: store))
            case "report": break
            default: return ["ok": false, "error": "unknownOp:\(op)"]
            }
            return result.merging(snapshot(strs(s["report"]))) { $1 }
        } catch {
            return fail(error).merging(snapshot(strs(s["report"]))) { $1 }
        }
    }

    func run(_ steps: [Any]) -> Reply { ["ok": true, "results": steps.map { step(obj($0)) }] }
}

// MARK: lease.run

final class FakeClock: LeaseClock {
    var now = ContinuousClock.now
}

func leaseRun(_ a: Obj) throws -> Reply {
    let clock = FakeClock()
    let api = ScriptedRelay()
    api.script = obj(a["relay"])
    var logs = 0
    var stops: [String] = []
    let kind = DeviceKind(rawValue: str(a["kind"]).isEmpty ? "agent-vm" : str(a["kind"])) ?? .agentVM
    let lease = LeaseClient(deviceId: str(a["deviceId"]), kind: kind, api: api, clock: clock,
                            hooks: LeaseHooks(conditions: { .agent }, didStopHolding: { stops.append($0.rawValue) }))
    lease.log = { _ in logs += 1 }
    let floor = (a["floor"] as? NSNumber).map { UInt64($0.int64Value) }
    lease.persistedEpochFloor = { floor }
    var results: [Any] = []
    for raw in arr(a["steps"]) {
        let s = obj(raw)
        switch str(s["op"]) {
        case "start": lease.start()
        case "tick": lease.tick()
        case "advance": clock.now = clock.now.advanced(by: .milliseconds(int(s["ms"])))
        case "handle":
            let m = obj(s["message"])
            if str(m["kind"]) == "lease", let l = try? decode(LeaseInfo.self, m["lease"] as Any) { lease.handle(.lease(l)) }
        case "script": api.script.merge(obj(s["relay"])) { $1 }
        default: break
        }
        results.append([
            "state": lease.state.rawValue, "leaseEpoch": Int(lease.leaseEpoch), "mayRequestGitHub": lease.mayRequestGitHub,
            "knownEpoch": lease.lastKnownLease.map { Int($0.epoch) } as Any? ?? NSNull(), "refusals": logs, "stops": stops,
        ] as Reply)
    }
    return ["ok": true, "results": results]
}

// MARK: http.run

struct ScriptedTransport: HTTPTransport {
    let replies: [Obj]
    let log: (Obj) -> Void
    let next: () -> Int

    func send(_ request: URLRequest) throws -> HTTPReply {
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let ts = Int64(request.value(forHTTPHeaderField: "WB-Timestamp") ?? "") ?? nowMs
        log(["method": request.httpMethod ?? "", "path": request.url?.path ?? "", "timestampDeltaSec": Int((Double(ts - nowMs) / 1000).rounded()), "nonceChars": (request.value(forHTTPHeaderField: "WB-Nonce") ?? "").count])
        let s = replies.isEmpty ? [:] : replies[min(next(), replies.count - 1)]
        if (s["transportError"] as? Bool) == true { throw URLError(.notConnectedToInternet) }
        var headers: [String: String] = [:]
        if let o = s["serverTimeOffsetMs"] as? NSNumber { headers["wb-server-time"] = String(nowMs + o.int64Value) }
        var body = (s["body"] as? String).map { Data($0.utf8) } ?? json(s["bodyJson"] ?? [String: Any]())
        if let o = s["errorServerTimeOffsetMs"] as? NSNumber {
            var e = obj(obj(s["bodyJson"])["error"])
            e["serverTime"] = nowMs + o.int64Value
            body = json(["error": e])
        }
        return HTTPReply(status: Int(int(s["status"], 200)), headers: headers, body: body)
    }
}

func httpRun(_ a: Obj) throws -> Reply {
    var sent: [Any] = []
    var i = 0
    let transport = ScriptedTransport(replies: arr(a["replies"]).map(obj), log: { sent.append($0) }, next: { defer { i += 1 }; return i })
    let client = RelayHTTPClient(baseURL: "https://relay.example", identity: try identity(a["identity"]), transport: transport, clockOffset: ClockOffset())
    var out: Reply = ["ok": true]
    do {
        switch str(a["call"]) {
        case "info": _ = try client.info()
        case "pairingResult": _ = try client.pairingResult(id: "p")
        case "latestView": _ = try client.latestView()
        case "createHandoff": _ = try client.createHandoff(leaseEpoch: 1, size: 1, chunks: 1)
        case "postEvents": _ = try client.postEvents(leaseEpoch: 1, events: [])
        case "events": _ = try client.events(after: 0, limit: 10)
        case "manifests": _ = try client.manifests()
        case "postWait": _ = try client.postWait(id: "w", expiresAt: 1, waitEnv: "e")
        case "waits": _ = try client.waits(after: 0)
        case "sharedPrefs": _ = try client.sharedPrefs()
        default: _ = try client.acquire()
        }
        out["callOk"] = true
    } catch let e as RelayAPIError {
        out["callOk"] = false
        switch e {
        case .http(let status, let code, _, _): out["errorKind"] = "http"; out["status"] = status; out["code"] = code
        case .unreachable: out["errorKind"] = "unreachable"
        }
        let marker = str(a["marker"])
        let sentence = RelayErrorMessage.key(for: e)
        out["sentenceGeneric"] = sentence == RelayErrorMessage.genericKey
        out["sentenceLeaksMarker"] = !marker.isEmpty && sentence.contains(marker)
    } catch {
        out["callOk"] = false
        out["errorKind"] = errorName(error)
    }
    out["requests"] = sent
    out["clockOffsetSec"] = Int((Double(client.clockOffsetMs) / 1000).rounded())
    return out
}

// MARK: main

func handle(_ command: Obj) -> Reply {
    let cmd = str(command["cmd"])
    do {
        if let f = stateless[cmd] { return try f(command) }
        if cmd == "flow.run" { return try Flow(command).run(arr(command["steps"])) }
        if cmd == "lease.run" { return try leaseRun(command) }
        if cmd == "http.run" { return try httpRun(command) }
        return ["ok": false, "error": "unknownCommand:\(cmd)"]
    } catch {
        return fail(error)
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
while let line = readLine() {
    guard !line.trimmingCharacters(in: .whitespaces).isEmpty, let command = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? Obj else { continue }
    var reply = handle(command)
    reply["id"] = command["id"] ?? NSNull()
    let data = (try? JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .fragmentsAllowed])) ?? Data("{\"ok\":false,\"error\":\"unserializable\"}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}
