// Pairing a new device (DESIGN 2.5): the QR link, the claim the new device makes, the approval an existing owner signs,
// and the trust chain every device keeps so a malicious relay cannot add devices.
import Foundation
import Crypto
import WaitBoardActivity

public enum PairingError: Error, Equatable {
    case badLink, badClaim, macMismatch, fingerprintMismatch, badApprovalSignature, wrongRelay, wrongPairing, wrongDevice, approverNotOwner, missingRevocationState, insecureRelayURL, missingVaultDigest, rotationPending, vaultBehind
}

/// What a new device takes from a verified approval.
public struct PairingResult: Equatable {
    public var vaultKey: Data
    public var epoch: UInt32
    public var digest: Data
    public var issuer: String
    public var revoked: Set<String>
}

/// The relay id as the relay renders it (base32 or base64url of 16 bytes) and the raw bytes that go into AADs.
public struct RelayIdentifier: Equatable {
    public let text: String
    public let bytes: Data
    public init?(_ text: String) {
        guard let b = [Base32.decode(text), Base64URL.decode(text)].compactMap({ $0 }).first(where: { $0.count == 16 }) else { return nil }
        self.text = text; self.bytes = b
    }
}

/// The relay address a device will send signed requests, setup secrets and pairing codes to: https, or plain http only for a machine's own loopback
/// (`localhost`, `127.0.0.1`, `[::1]`, `*.localhost`) so development works. No credentials in the URL.
public enum RelayURL {
    /// `WB_ALLOW_HTTP_HOSTS` (comma separated, exact host names) lists further hosts that may use plain http: for the end-to-end run, where the agent in a container
    /// reaches the relay on the host as `host.docker.internal`. Never set it in a real installation.
    public static func isAllowed(_ text: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let c = URLComponents(string: text), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(), !host.isEmpty, c.user == nil, c.password == nil else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        let extra = (environment["WB_ALLOW_HTTP_HOSTS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]" || host.hasSuffix(".localhost") || extra.contains(host)
    }
}

public struct PairingLink: Equatable {
    public var relayURL: String
    public var pairingId: String       // 26 base32 characters
    public var code: String            // 26 base32 characters, never sent to the relay
    public var approverFingerprint: String
    /// The approver's role as shown in the QR (out of band, so trustworthy); only an owner may admit a device.
    public var approverRole: DeviceRole

    public init(relayURL: String, pairingId: String, code: String, approverFingerprint: String, approverRole: DeviceRole = .owner) {
        self.relayURL = relayURL; self.pairingId = pairingId; self.code = code; self.approverFingerprint = approverFingerprint; self.approverRole = approverRole
    }

    public static func new(relayURL: String, approver: DeviceIdentity, role: DeviceRole = .owner) -> PairingLink {
        PairingLink(relayURL: relayURL, pairingId: Base32.encode((0..<16).map { _ in UInt8.random(in: 0...255) }),
                    code: Base32.encode((0..<16).map { _ in UInt8.random(in: 0...255) }), approverFingerprint: approver.fingerprint, approverRole: role)
    }

    public var url: String {
        var c = URLComponents()
        c.scheme = "waitboard"; c.host = "pair"
        c.queryItems = [.init(name: "v", value: "1"), .init(name: "u", value: relayURL), .init(name: "p", value: pairingId),
                        .init(name: "c", value: code), .init(name: "f", value: approverFingerprint), .init(name: "r", value: approverRole.rawValue)]
        return c.string ?? ""
    }

    public static func parse(_ text: String) throws -> PairingLink {
        guard let c = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), c.scheme == "waitboard", c.host == "pair" else { throw PairingError.badLink }
        func q(_ n: String) -> String? { c.queryItems?.first { $0.name == n }?.value }
        guard q("v") == "1", let u = q("u"), let p = q("p"), let code = q("c"), let f = q("f"), let r = q("r").flatMap(DeviceRole.init(rawValue:)),
              p.count == 26, Base32.decode(p) != nil, code.count == 26, Base32.decode(code)?.count == 16, RelayURL.isAllowed(u) else { throw PairingError.insecureRelayURL }
        guard r == .owner else { throw PairingError.approverNotOwner }
        return PairingLink(relayURL: u, pairingId: p, code: code, approverFingerprint: f, approverRole: r)
    }

    var codeKey: SymmetricKey { SymmetricKey(data: Base32.decode(code) ?? Data()) }
    var metaKey: SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: codeKey, salt: Data(), info: Data("wb/v1/pairmeta".utf8), outputByteCount: 32) }
}

public enum PairingTranscript {
    /// `"WBPAIR1" || pairingId || signPub || kxPub || kind` (pairing id and kind as their UTF-8 text).
    public static func bytes(pairingId: String, signPub: Data, kxPub: Data, kind: DeviceKind) -> Data {
        Data("WBPAIR1".utf8) + Data(pairingId.utf8) + signPub + kxPub + Data(kind.rawValue.utf8)
    }
}

/// What the new device sends to `POST /v1/pairings/{id}/claim`.
public struct PairingClaim: Codable, Equatable {
    public var signPub: String
    public var kxPub: String
    public var kind: DeviceKind
    public var encMetaForApprover: String
    public var mac: String
    public var selfSig: String
}

public struct DeviceMeta: Codable, Equatable {
    public var name: String
    public var model: String
    /// An iPhone's widget key (32 bytes, base64url): the holders seal that phone's Live Activity card under it (DESIGN 7.5). Only in the sealed metadata (vault
    /// key), never in clear and never in the pairing claim. Absent for every other device and for an older build, which a holder then sends no card.
    public var liveKey: String?
    public init(name: String, model: String, liveKey: String? = nil) { self.name = name; self.model = model; self.liveKey = liveKey }

    /// The widget key as bytes; nil when absent or not 32 bytes of strict base64url.
    public var liveKeyBytes: Data? {
        guard let k = liveKey, k.utf8.count == 43, let d = Base64URL.decode(k), d.count == LiveSeal.keyBytes else { return nil }
        return d
    }
}

public enum PairingClaimant {
    /// Build the claim (what N does after scanning). N cannot seal its metadata to E's key (it only knows E's fingerprint), so the name travels
    /// under a key derived from the pairing code, which the relay never sees; E opens it with the same code.
    public static func makeClaim(link: PairingLink, identity: DeviceIdentity, kind: DeviceKind, meta: DeviceMeta) throws -> PairingClaim {
        let t = PairingTranscript.bytes(pairingId: link.pairingId, signPub: identity.signPub, kxPub: identity.kxPub, kind: kind)
        let mac = Data(HMAC<SHA256>.authenticationCode(for: t, using: link.codeKey))
        let metaBox = try ChaChaPoly.seal(JSONEncoder().encode(meta), using: link.metaKey, authenticating: t)
        return PairingClaim(signPub: Base64URL.encode(identity.signPub), kxPub: Base64URL.encode(identity.kxPub), kind: kind,
                            encMetaForApprover: Base64URL.encode(metaBox.combined), mac: Base64URL.encode(mac),
                            selfSig: Base64URL.encode(try identity.signKey.signature(for: t)))
    }
}

public enum PairingApprover {
    /// Check a claim fetched from the relay against the QR's code (step "verify mac"). Throws `macMismatch` for a claim that did not come from the QR.
    public static func verify(claim: PairingClaim, link: PairingLink) throws -> (signPub: Data, kxPub: Data) {
        guard let sp = Base64URL.decode(claim.signPub), sp.count == 32, let kp = Base64URL.decode(claim.kxPub), kp.count == 32,
              let mac = Base64URL.decode(claim.mac), let sig = Base64URL.decode(claim.selfSig),
              let pub = StrictEd25519.publicKey(sp) else { throw PairingError.badClaim }
        let t = PairingTranscript.bytes(pairingId: link.pairingId, signPub: sp, kxPub: kp, kind: claim.kind)
        guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: t, using: link.codeKey) else { throw PairingError.macMismatch }
        guard pub.isValidSignature(sig, for: t) else { throw PairingError.badClaim }
        return (sp, kp)
    }

    /// The claimant's name and model, opened with the pairing code.
    public static func meta(of claim: PairingClaim, link: PairingLink) -> DeviceMeta? {
        guard let sp = Base64URL.decode(claim.signPub), let kp = Base64URL.decode(claim.kxPub), let raw = Base64URL.decode(claim.encMetaForApprover),
              let box = try? ChaChaPoly.SealedBox(combined: raw) else { return nil }
        let t = PairingTranscript.bytes(pairingId: link.pairingId, signPub: sp, kxPub: kp, kind: claim.kind)
        guard let plain = try? ChaChaPoly.open(box, using: link.metaKey, authenticating: t) else { return nil }
        return try? JSONDecoder().decode(DeviceMeta.self, from: plain)
    }
}

/// What an owner signs when it admits a device. The shape is the one the relay validates (`approval` in its request schemas).
public struct Approval: Codable, Equatable {
    public struct Device: Codable, Equatable {
        public var deviceId: String
        public var signPub: String
        public var kxPub: String
        public var kind: DeviceKind
        public init(deviceId: String, signPub: String, kxPub: String, kind: DeviceKind) { self.deviceId = deviceId; self.signPub = signPub; self.kxPub = kxPub; self.kind = kind }
    }
    public var v: Int = 1
    public var pairingId: String
    public var relayId: String
    public var approverDeviceId: String
    public var device: Device
    public var role: DeviceRole
    public var vaultEpoch: UInt32
    public var wraps: [WrapEntry]
    /// The approver's own trusted set at approval time. The new device authenticated the approver by fingerprint, so it may seed its trust list with these ids.
    public var trustedDeviceIds: [String]?
    /// The subset of `trustedDeviceIds` that are owners (signed, so a new device learns who may vouch for others without asking the relay).
    public var trustedOwnerIds: [String]?
    /// Every device the approver has seen revoked. The new device starts with these in its own revoked set, so a relay that drops a revocation from its list
    /// cannot get a revoked owner trusted again by someone who joined later.
    public var revokedDeviceIds: [String]?
    /// The chain digest of `vaultEpoch` (`VaultChain`, base64url) and the owner that issued that epoch: where the new device starts following rotations from.
    public var vaultDigest: String?
    public var vaultIssuer: String?

    public init(pairingId: String, relayId: String, approverDeviceId: String, device: Device, role: DeviceRole, vaultEpoch: UInt32, wraps: [WrapEntry],
                trustedDeviceIds: [String]? = nil, trustedOwnerIds: [String]? = nil, revokedDeviceIds: [String]? = nil, vaultDigest: String? = nil, vaultIssuer: String? = nil) {
        self.pairingId = pairingId; self.relayId = relayId; self.approverDeviceId = approverDeviceId; self.device = device; self.role = role
        self.vaultEpoch = vaultEpoch; self.wraps = wraps; self.trustedDeviceIds = trustedDeviceIds; self.trustedOwnerIds = trustedOwnerIds
        self.revokedDeviceIds = revokedDeviceIds; self.vaultDigest = vaultDigest; self.vaultIssuer = vaultIssuer
    }

    /// Sorted keys, no whitespace: the bytes the signature covers.
    public var canonicalJSON: String {
        typealias V = CanonicalJSON.Value
        var fields: [String: V] = [
            "v": .int(Int64(v)), "pairingId": .string(pairingId), "relayId": .string(relayId), "approverDeviceId": .string(approverDeviceId),
            "device": .object(["deviceId": .string(device.deviceId), "signPub": .string(device.signPub), "kxPub": .string(device.kxPub), "kind": .string(device.kind.rawValue)]),
            "role": .string(role.rawValue), "vaultEpoch": .int(Int64(vaultEpoch)),
            "wraps": .array(wraps.map { .object(["deviceId": .string($0.deviceId), "wrap": .string($0.wrap)]) }),
        ]
        if let t = trustedDeviceIds { fields["trustedDeviceIds"] = .array(t.sorted().map { .string($0) }) }
        if let t = trustedOwnerIds { fields["trustedOwnerIds"] = .array(t.sorted().map { .string($0) }) }
        if let t = revokedDeviceIds { fields["revokedDeviceIds"] = .array(t.sorted().map { .string($0) }) }
        if let t = vaultDigest { fields["vaultDigest"] = .string(t) }
        if let t = vaultIssuer { fields["vaultIssuer"] = .string(t) }
        return CanonicalJSON.encode(.object(fields))
    }

    public func sign(with approver: DeviceIdentity) throws -> String { Base64URL.encode(try approver.signKey.signature(for: Data(canonicalJSON.utf8))) }

    public func verify(signature: String, approverSignPub: Data) -> Bool {
        guard let sig = Base64URL.decode(signature), let key = StrictEd25519.publicKey(approverSignPub) else { return false }
        return key.isValidSignature(sig, for: Data(canonicalJSON.utf8))
    }
}

public extension PairingApprover {
    /// E's side after `verify`: wrap the vault key for the new device and sign the approval.
    static func approve(link: PairingLink, claim: PairingClaim, claimKeys: (signPub: Data, kxPub: Data), approver: DeviceIdentity, relayId: RelayIdentifier,
                        vaultKey: Data, vaultEpoch: UInt32, vaultDigest: Data? = nil, vaultIssuer: String? = nil, role: DeviceRole, trusted: Set<String> = [], trustedOwners: Set<String> = [],
                        revoked: Set<String> = []) throws -> (approval: Approval, signature: String) {
        // without the chain digest the approval would start the new device from the genesis digest, which only epoch 1 has: refuse instead of signing a lie
        guard vaultDigest != nil || vaultEpoch == 1 else { throw PairingError.missingVaultDigest }
        let id = DeviceIdentity.deviceId(signPub: claimKeys.signPub, kxPub: claimKeys.kxPub)
        guard let idBytes = DeviceIdentity.idBytes(of: id) else { throw PairingError.badClaim }
        let wrap = try VaultWrap.wrap(vaultKey: vaultKey, recipientKx: claimKeys.kxPub, recipientId: idBytes, epoch: vaultEpoch, relayId: relayId.bytes)
        let a = Approval(pairingId: link.pairingId, relayId: relayId.text, approverDeviceId: approver.deviceId,
                         device: .init(deviceId: id, signPub: Base64URL.encode(claimKeys.signPub), kxPub: Base64URL.encode(claimKeys.kxPub), kind: claim.kind),
                         role: role, vaultEpoch: vaultEpoch, wraps: [WrapEntry(deviceId: id, wrap: Base64URL.encode(wrap))], trustedDeviceIds: Array(trusted).sorted(), trustedOwnerIds: Array(trustedOwners).sorted(),
                         revokedDeviceIds: Array(revoked).sorted(), vaultDigest: Base64URL.encode(vaultDigest ?? VaultChain.genesis(relayId: relayId.bytes)), vaultIssuer: vaultIssuer)
        return (a, try a.sign(with: approver))
    }
}

public extension PairingClaimant {
    /// N's side of `GET /v1/pairings/{id}/result`: authenticate E from the QR fingerprint, check the signature, and unwrap the vault key.
    static func finish(link: PairingLink, identity: DeviceIdentity, approval: Approval, signature: String, approverSignPub: Data, approverKxPub: Data,
                       relayId: RelayIdentifier) throws -> PairingResult {
        guard DeviceIdentity.fingerprint(signPub: approverSignPub, kxPub: approverKxPub) == link.approverFingerprint,
              DeviceIdentity.deviceId(signPub: approverSignPub, kxPub: approverKxPub) == approval.approverDeviceId else { throw PairingError.fingerprintMismatch }
        guard approval.verify(signature: signature, approverSignPub: approverSignPub) else { throw PairingError.badApprovalSignature }
        guard approval.relayId == relayId.text else { throw PairingError.wrongRelay }
        guard approval.pairingId == link.pairingId else { throw PairingError.wrongPairing }
        guard approval.device.deviceId == identity.deviceId, approval.device.signPub == Base64URL.encode(identity.signPub),
              approval.device.kxPub == Base64URL.encode(identity.kxPub) else { throw PairingError.wrongDevice }
        guard let w = approval.wraps.first(where: { $0.deviceId == identity.deviceId }), let wrap = Base64URL.decode(w.wrap) else { throw PairingError.wrongDevice }
        // the approver signed what it had seen revoked and where the vault chain stands; an approval without them (an older build) is refused, because it would
        // leave this device with no revocation history at all
        guard let revoked = approval.revokedDeviceIds, revoked.allSatisfy(DeviceIdentity.isCanonical), !revoked.contains(approval.approverDeviceId), !revoked.contains(identity.deviceId),
              let digest = approval.vaultDigest.flatMap(Base64URL.decode), digest.count == 32, approval.vaultIssuer.map(DeviceIdentity.isCanonical) ?? true,
              approval.vaultEpoch != 1 || digest == VaultChain.genesis(relayId: relayId.bytes) else { throw PairingError.missingRevocationState }
        let key = try VaultWrap.unwrap(wrap, identity: identity, relayId: relayId.bytes, epoch: approval.vaultEpoch)
        return PairingResult(vaultKey: key, epoch: approval.vaultEpoch, digest: digest, issuer: approval.vaultIssuer ?? approval.approverDeviceId, revoked: Set(revoked))
    }
}

/// A device as `GET /v1/devices` lists it.
public struct DeviceRecord: Codable, Equatable {
    public var deviceId: String
    public var kind: DeviceKind
    public var role: DeviceRole
    public var signPub: String
    public var kxPub: String
    public var approval: Approval?
    public var approvalSig: String?
    public var approvedBy: String?
    public var metaEnv: String?
    public var statusEnv: String?
    public var eligible: Bool?
    public var score: Int?
    public var tier: DeviceTier?
    public var viewing: Bool?
    public var lastSeenMs: Int64?
    public var revoked: Bool?
    /// The device's own signed declaration that it left (2.7). Only the relay's copy; it counts only after `LeaveAttestation.verify`.
    public var leave: LeaveDeclaration?
}

/// Which devices this device trusts (2.5, last bullet). Seeds are itself, the approver whose fingerprint it checked, and the ids that approver
/// vouched for in its signed approval. Every other device joins through an approval signed by a device that is already trusted: trust flows
/// from approver to child only. A forged record naming an attacker as the approver of a trusted device therefore adds nothing.
public struct TrustChain: Equatable {
    public private(set) var trusted: Set<String>
    /// Roles that come from signed data only: the seeds' roles (stored locally when the seed was made) and, for every other device, the role in the
    /// approval an owner already in this table signed. The `role` field of a record the relay lists is never consulted.
    public private(set) var verifiedRoles: [String: DeviceRole]
    private let seeds: [String: DeviceRole]
    /// The enrollment roots that may be stored: never derived trust, never a revoked id.
    public var persistableSeeds: [String: DeviceRole] { seeds.filter { !chainRevoked.contains($0.key) } }
    private let relayId: String?
    /// Devices whose revocation is backed by something this device can check: a revoked set in a signed vault rotation, or a revocation this device carried out
    /// itself. Persisted, permanent, and the relay's list can never un-revoke one of these.
    public private(set) var chainRevoked: Set<String> = []
    /// Devices the relay's last list marks revoked that `chainRevoked` does not hold: the relay's claim, nothing more. They are untrusted (with everything that
    /// hangs below them) while the list says so, replaced by every `update`, and never persisted, so a relay that stops saying it gives them back at once.
    public private(set) var relayFlagged: Set<String> = []

    /// `seeds`: id to role. A seed whose role is unknown must be given `.agent`: only a known owner can vouch for others.
    public init(seeds: [String: DeviceRole], relayId: String? = nil, revoked: some Sequence<String> = [String]()) {
        let gone = Set(revoked)
        let clean = seeds.filter { DeviceIdentity.isCanonical($0.key) && !gone.contains($0.key) }
        self.seeds = clean; self.relayId = relayId; trusted = Set(clean.keys); verifiedRoles = clean
        chainRevoked = gone.filter(DeviceIdentity.isCanonical)
    }

    public mutating func markRevoked(_ ids: some Sequence<String>) { chainRevoked.formUnion(ids.filter(DeviceIdentity.isCanonical)); relayFlagged.subtract(chainRevoked) }

    public func isOwner(_ deviceId: String) -> Bool { trusted.contains(deviceId) && verifiedRoles[deviceId] == .owner }

    /// Recompute from the relay's list. The relay can only remove devices from the result, never add one: every addition needs a valid signature by an
    /// owner that is already trusted. Devices revoked in the chain or flagged by the relay's list are dropped first (a flag only for this computation, `relayFlagged`); a device id that appears twice is ignored entirely (the relay is lying about
    /// one of them); the approval must name this relay and agree with the record's kind.
    public mutating func update(devices: [DeviceRecord]) {
        relayFlagged = Set(devices.filter { $0.revoked == true }.map(\.deviceId).filter(DeviceIdentity.isCanonical)).subtracting(chainRevoked)
        let revoked = chainRevoked.union(relayFlagged)
        var counts: [String: Int] = [:]
        for d in devices where DeviceIdentity.isCanonical(d.deviceId) { counts[d.deviceId, default: 0] += 1 }
        let duplicated = Set(counts.filter { $0.value > 1 }.keys)
        let usable = devices.filter { DeviceIdentity.isCanonical($0.deviceId) && !duplicated.contains($0.deviceId) }
        let byId = Dictionary(uniqueKeysWithValues: usable.map { ($0.deviceId, $0) })
        // candidate edges: valid signature by the approver's key (which hashes to its id), consistent with the child's record
        var edges: [(approver: String, child: String, role: DeviceRole)] = []
        for d in usable where !revoked.contains(d.deviceId) {
            guard let a = d.approval, let sig = d.approvalSig, a.device.deviceId == d.deviceId, let approver = byId[a.approverDeviceId], !revoked.contains(approver.deviceId),
                  a.device.kind == d.kind, relayId.map({ $0 == a.relayId }) ?? true,
                  let signPub = Base64URL.decode(approver.signPub), let kxPub = Base64URL.decode(approver.kxPub),
                  DeviceIdentity.deviceId(signPub: signPub, kxPub: kxPub) == approver.deviceId,
                  let cs = Base64URL.decode(d.signPub), let ck = Base64URL.decode(d.kxPub), DeviceIdentity.deviceId(signPub: cs, kxPub: ck) == d.deviceId,
                  a.device.signPub == d.signPub, a.device.kxPub == d.kxPub, a.verify(signature: sig, approverSignPub: signPub) else { continue }
            edges.append((approver.deviceId, d.deviceId, a.role))
        }
        var roles = seeds.filter { !revoked.contains($0.key) }
        var changed = true
        while changed {
            changed = false
            for e in edges where roles[e.approver] == .owner && roles[e.child] == nil { roles[e.child] = e.role; changed = true }
        }
        verifiedRoles = roles
        trusted = Set(roles.keys)
    }

    public func isTrusted(_ deviceId: String) -> Bool { trusted.contains(deviceId) }
}
