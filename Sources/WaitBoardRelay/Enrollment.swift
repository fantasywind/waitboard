// Setting up a relay (the first, owner device) and joining one by pairing (DESIGN 2.2, 2.5, 2.7): the flows, without any UI.
import Foundation
import Crypto
import WaitBoardCore

public enum EnrollmentError: Error, Equatable {
    case alreadyInitialized, notInitialized, protocolUnsupported, timedOut, rejected, relayIdMissing, corruptTrustRecord, legacyTrustRecord, trustRecordMismatch, legacyReceiverRecord
    /// `config` is there but the keys, the vault key or the trust record are not: a half deleted or tampered enrollment. Never treated as "not enrolled yet".
    case incompleteState
}

extension EnrollmentError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .legacyTrustRecord, .legacyReceiverRecord, .corruptTrustRecord, .trustRecordMismatch, .incompleteState: return "The stored relay state cannot be used (\(self)). Leave the relay and pair this device again."
        default: return nil
        }
    }
}

public struct EnrolledDevice {
    public var config: RelayConfig
    public var identity: DeviceIdentity
    public var keyring: VaultKeyring
    public var trustSeeds: [String: DeviceRole]
}

extension EnrolledDevice {
    /// The session for this enrollment. The store must be the one the enrollment was written to.
    public func session(store: KeyStore, transport: HTTPTransport = URLSessionTransport()) throws -> RelaySession {
        let api = RelayHTTPClient(baseURL: config.relayURL, identity: identity, transport: transport)
        return try RelaySession(config: config, identity: identity, keyring: keyring, api: api, trustedSeeds: trustSeeds, store: store)
    }
}

public enum Enrollment {
    /// The relay id that wraps made before the relay assigned one are bound to (see the note in DESIGN 2.2): 16 zero bytes.
    public static let setupRelayId = Data(count: 16)

    /// A new enrollment starts from nothing: whatever the store holds is wiped and a brand new identity is written. An existing item is never read or reused, so an item that
    /// somebody planted under one of our names (with an ACL of its own) cannot become this device's key. On the agent's Keychain store the first write of each name replaces
    /// whatever is left in the way (`KeychainKeyStore`).
    static func startFresh(store: KeyStore) throws -> DeviceIdentity {
        try store.wipe()
        let identity = DeviceIdentity()
        try store.saveIdentity(identity)
        return identity
    }

    /// Step 1 to 5 of 2.2: generate keys and the vault key, wrap it for ourselves, `POST /v1/setup`.
    /// The relay assigns its id during setup, so the self wrap (which nobody else ever reads) and the first metadata object are bound to `setupRelayId`;
    /// the metadata is published again under the real id right after.
    public static func setUp(relayURL: String, setupSecret: String, meta: DeviceMeta, store: KeyStore, transport: HTTPTransport = URLSessionTransport()) throws -> EnrolledDevice {
        guard RelayURL.isAllowed(relayURL) else { throw PairingError.insecureRelayURL }      // the setup secret goes to this address
        let identity = try startFresh(store: store)
        let api = RelayHTTPClient(baseURL: relayURL, identity: identity, transport: transport)
        let info = try api.info()
        guard info.protocols.contains(1) else { throw EnrollmentError.protocolUnsupported }
        guard !info.initialized else { throw EnrollmentError.alreadyInitialized }
        let vaultKey = VaultWrap.newVaultKey()
        let wrap = try VaultWrap.wrap(vaultKey: vaultKey, recipientKx: identity.kxPub, recipientId: identity.deviceIdBytes, epoch: 1, relayId: setupRelayId)
        let metaEnv = try Envelope.seal(plaintext: ObjectCodec.encode(meta, schema: 1), type: .deviceMeta, vaultEpoch: 1, vaultKey: vaultKey, sender: identity.deviceIdBytes,
                                        context: EnvelopeContext(relayId: setupRelayId, objectId: RelayObjectId.device(identity.deviceId)))
        let device = SetupDevice(deviceId: identity.deviceId, signPub: Base64URL.encode(identity.signPub), kxPub: Base64URL.encode(identity.kxPub),
                                 kind: .mac, role: .owner, encMeta: Base64URL.encode(metaEnv))
        let r = try api.setup(secret: setupSecret, device: device, vault: VaultRotation(epoch: 1, wraps: [WrapEntry(deviceId: identity.deviceId, wrap: Base64URL.encode(wrap))]))
        guard let rid = RelayIdentifier(r.relayId) else { throw EnrollmentError.relayIdMissing }
        let keyring = VaultKeyring(store: store)
        try keyring.install(vaultKey, epoch: 1, digest: VaultChain.genesis(relayId: rid.bytes), issuer: identity.deviceId)
        let config = RelayConfig(relayURL: relayURL, relayId: r.relayId, deviceId: identity.deviceId, kind: .mac, role: .owner)
        let session = try RelaySession(config: config, identity: identity, keyring: keyring, api: api, store: store)
        try session.rememberMeta(meta)
        try api.putMeta(session.sealMeta(meta))
        try session.markPublished()
        try store.write("config", JSONEncoder().encode(config))
        return EnrolledDevice(config: config, identity: identity, keyring: keyring, trustSeeds: [identity.deviceId: .owner])
    }

    /// The claimant side of 2.5: claim with the QR's code, wait for the approver, verify it, unwrap the vault key.
    public static func join(link: PairingLink, kind: DeviceKind, meta: DeviceMeta, store: KeyStore, transport: HTTPTransport = URLSessionTransport(),
                            pollEvery: TimeInterval = 2, timeout: TimeInterval = 300, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                            now: () -> Date = { Date() }) throws -> EnrolledDevice {
        guard link.approverRole == .owner else { throw PairingError.approverNotOwner }
        guard RelayURL.isAllowed(link.relayURL) else { throw PairingError.insecureRelayURL }
        let identity = try startFresh(store: store)
        let api = RelayHTTPClient(baseURL: link.relayURL, identity: identity, transport: transport)
        let info = try api.info()
        guard info.protocols.contains(1) else { throw EnrollmentError.protocolUnsupported }
        guard info.initialized, let rid = info.relayId.flatMap(RelayIdentifier.init) else { throw EnrollmentError.notInitialized }
        try api.claimPairing(id: link.pairingId, claim: try PairingClaimant.makeClaim(link: link, identity: identity, kind: kind, meta: meta))
        let deadline = now().addingTimeInterval(timeout)
        while now() < deadline {
            sleep(pollEvery)
            guard let r = try api.pairingResult(id: link.pairingId) else { continue }
            let approverSign = Base64URL.decode(r.approverSignPub) ?? Data(), approverKx = Base64URL.decode(r.approverKxPub) ?? Data()
            let joined = try PairingClaimant.finish(link: link, identity: identity, approval: r.approval, signature: r.approvalSig,
                                                               approverSignPub: approverSign, approverKxPub: approverKx, relayId: rid)
            let keyring = VaultKeyring(store: store)
            try keyring.install(joined.vaultKey, epoch: joined.epoch, digest: joined.digest, issuer: joined.issuer)
            let config = RelayConfig(relayURL: link.relayURL, relayId: rid.text, deviceId: identity.deviceId, kind: kind, role: r.approval.role)
            let seeds = joinSeeds(approval: r.approval, identity: identity)
            let session = try RelaySession(config: config, identity: identity, keyring: keyring, api: api, trustedSeeds: seeds, revoked: joined.revoked, store: store)
            try session.rememberMeta(meta)
            if (try? api.putMeta(session.sealMeta(meta))) != nil { try session.markPublished() }
            try store.write("config", JSONEncoder().encode(config))
            return EnrolledDevice(config: config, identity: identity, keyring: keyring, trustSeeds: session.trustSeedTable)
        }
        throw EnrollmentError.timedOut
    }

    /// The enrollment roots of a device that joined: itself, the approver whose fingerprint it checked (an owner: it showed the QR code) and the roots the approver
    /// signed (its own direct roots, never what it only derived through an approval chain: those the new device works out for itself from the signed approvals,
    /// so that revoking an approver takes the devices that depend on it away again, 2.7). A device the approver vouched for is trusted, and an owner among them
    /// may vouch in turn.
    static func joinSeeds(approval: Approval, identity: DeviceIdentity) -> [String: DeviceRole] {
        var seeds: [String: DeviceRole] = [identity.deviceId: approval.role, approval.approverDeviceId: .owner]
        for id in approval.trustedDeviceIds ?? [] where seeds[id] == nil { seeds[id] = .agent }
        for id in approval.trustedOwnerIds ?? [] { seeds[id] = .owner }
        return seeds
    }

    /// Reopen a stored enrollment (app launch, agent restart). Nil when this device never joined a relay.
    ///
    /// `requireComplete` is for a store that keeps the identity in the agent's Keychain items: `config` is written last, so once it is there the keys, the vault key and the
    /// trust record (written by the first session, or by the move into the Keychain for an older enrollment) must be there too. A store that lost one of them is refused
    /// (`incompleteState`); it is not "enrolled nowhere", which would let a fresh start replace it or a session run with nothing to compare against. The other stores (the app's
    /// own Keychain items, a file) keep the old reading: an enrollment of an older release has no trust record until its first session writes one.
    public static func restore(store: KeyStore, requireComplete: Bool = false) throws -> EnrolledDevice? {
        guard let d = try store.read("config") else { return nil }
        let config = try JSONDecoder().decode(RelayConfig.self, from: d)
        guard let identity = try store.loadIdentity() else { if requireComplete { throw EnrollmentError.incompleteState }; return nil }
        let keyring = VaultKeyring(store: store)
        guard keyring.hasKey else { if requireComplete { throw EnrollmentError.incompleteState }; return nil }
        let record = try TrustRecord.load(from: store, relayId: config.relayId, deviceId: config.deviceId)
        if requireComplete, record == nil { throw EnrollmentError.incompleteState }
        var seeds = record?.seeds ?? [:]
        seeds[identity.deviceId] = config.role
        return EnrolledDevice(config: config, identity: identity, keyring: keyring, trustSeeds: seeds)
    }

    /// Forget the relay on this device (leave): keys, vault keys, trust list.
    public static func forget(store: KeyStore) throws { try store.wipe() }
}

/// The approver side of 2.5 (an existing owner device).
public final class PairingHost {
    public struct Pending: Equatable {
        public var meta: DeviceMeta?
        public var kind: DeviceKind
        public var fingerprint: String
        public var claim: PairingClaim
        public var signPub: Data
        public var kxPub: Data
    }

    public let link: PairingLink
    private let session: RelaySession
    private let client: RelayHTTPClient

    public init(session: RelaySession, client: RelayHTTPClient) throws {
        guard session.config.role == .owner else { throw PairingError.approverNotOwner }   // an agent never shows a pairing QR
        self.session = session; self.client = client
        link = PairingLink.new(relayURL: session.config.relayURL, approver: session.identity, role: .owner)
        try client.createPairing(id: link.pairingId)
    }

    /// The claim made against this pairing, once there is one. A claim whose HMAC fails did not come from the QR: the pairing is cancelled.
    public func pending() throws -> Pending? {
        let s = try client.pairing(id: link.pairingId)
        guard s.state == "claimed", let claim = s.claim else { return nil }
        do {
            let keys = try PairingApprover.verify(claim: claim, link: link)
            return Pending(meta: PairingApprover.meta(of: claim, link: link), kind: claim.kind, fingerprint: DeviceIdentity.fingerprint(signPub: keys.signPub, kxPub: keys.kxPub),
                           claim: claim, signPub: keys.signPub, kxPub: keys.kxPub)
        } catch {
            try? client.cancelPairing(id: link.pairingId)
            throw error
        }
    }

    public func approve(_ p: Pending) throws {
        // catch up first: the new device gets the key and the trust this device holds, so they must be current. A revocation that is on the list but that the
        // vault chain does not carry yet means the key is about to change (or the relay is hiding the rotation): do not hand out the old one.
        try session.prepareToApprove()
        guard let key = session.keyring.currentKey else { throw VaultError.noKey }
        let role: DeviceRole = p.kind.isAgent ? .agent : .owner
        let (approval, sig) = try PairingApprover.approve(link: link, claim: p.claim, claimKeys: (p.signPub, p.kxPub), approver: session.identity, relayId: session.relayId,
                                                          vaultKey: key, vaultEpoch: session.keyring.epoch, vaultDigest: session.vaultDigest,
                                                          vaultIssuer: session.keyring.issuer, role: role, trusted: Set(session.trustSeedTable.keys), trustedOwners: Set(session.trustSeedTable.filter { $0.value == .owner }.keys),
                                                          revoked: session.chainRevoked)
        try client.approvePairing(id: link.pairingId, approval: approval, signature: sig)
    }

    public func reject() { try? client.cancelPairing(id: link.pairingId) }
}

public extension RelaySession {
    /// Revoke `deviceId`: a new vault key, wrapped for every remaining device, then the relay call (2.7). Installs the new key once the relay accepts.
    func revoke(deviceId target: String, client: RelayHTTPClient) throws {
        // leaving: the relay never takes wraps from the device that goes (it could pick who receives the new key), so there is no rotation to send
        // and no key to install. It marks the device revoked and asks an owner to rotate (`completePendingRotation`), and it hands the owners the declaration
        // signed here: that, not the relay's word, is what makes the owners treat this as a sign-out.
        if target == identity.deviceId {
            // catch up with the vault first and sign only the epoch this device holds: a number the relay reports is its word, and a declaration
            // made for an epoch nobody holds yet could be kept and used later. A device that cannot catch up sends no declaration at all
            try refreshVaultKey()
            try client.revoke(deviceId: target, rotation: nil, leave: try LeaveAttestation.sign(identity: identity, relayId: relayId.bytes, vaultEpoch: keyring.epoch, now: relayTime()))
            return
        }
        try revokeOther(target, client: client) { try client.revoke(deviceId: target, rotation: $0) }
    }

    /// Revoke someone else: the new vault key for everyone who stays, sent through `send` (the relay call that carries the rotation), installed once the relay accepts.
    internal func revokeOther(_ target: String, client: RelayHTTPClient, send: (VaultRotation) throws -> Void) throws {
        let list = try client.devices()
        // the target counts as revoked before trust is recomputed: a device that is trusted only through the revoked one must not get the new key. So do the
        // devices that were trusted only through it (its subtree, 2.7): they are revoked as well, and the chain carries them to every other device
        try markRevoked(all: withSubtrees(of: [target], devices: list.devices))
        guard let previous = vaultDigest else { throw VaultError.unattested }
        let (key, rotation, digest) = try VaultRotator.rotate(currentEpoch: keyring.epoch, previousDigest: previous, remaining: try rotationRecipients(from: list.devices, excluding: target),
                                                              relayId: relayId.bytes, signer: identity, revoked: target, revokedSet: chainRevoked)
        try send(rotation)
        carrySharedPrefs()
        try keyring.install(key, epoch: rotation.epoch, digest: digest, issuer: identity.deviceId)
        try markRevoked(target)
    }

    /// Leave the relay: send the signed declaration, then forget this device's identity, the vault keys and the trust record whether or not the relay took
    /// it. A declaration the relay still holds after a failed sign-out is the one thing that must not outlive the identity: the owners may act on it later.
    /// Returns the error of the sign-out when there was one (the identity is gone anyway), and throws only when the local wipe fails.
    func leaveRelay(client: RelayHTTPClient, store: KeyStore) throws -> Error? {
        var failure: Error?
        do { try revoke(deviceId: identity.deviceId, client: client) } catch { failure = error }
        try Enrollment.forget(store: store)
        return failure
    }

    /// The devices of `devices` that signed themselves out and can prove it: marked revoked by the relay, not in `chainRevoked`, a device this device trusts when the
    /// relay's flags are left out (an agent or an owner, directly or through an approval chain), and carrying a `leave` signed by that device's own key for this
    /// relay and the vault epoch this device holds now, made at most `LeaveAttestation.maxAge` ago. A declaration from an earlier epoch, an older one, for another relay or device, with a bad signature or from a device
    /// nobody here trusts does not count: the relay may flag whatever it likes, it cannot sign for a device.
    func confirmedLeavers(in devices: [DeviceRecord], now: Date = Date()) -> Set<String> {
        let t = trustedIgnoringRelayFlags(devices: devices)
        let known = chainRevoked, epoch = keyring.epoch
        var out = Set<String>()
        for d in devices where d.revoked == true && !known.contains(d.deviceId) && t.contains(d.deviceId) {
            guard let l = d.leave, l.vaultEpoch == epoch, LeaveAttestation.isFresh(l, now: now), let sp = Base64URL.decode(d.signPub), let kx = Base64URL.decode(d.kxPub),
                  LeaveAttestation.verify(l, deviceId: d.deviceId, signPub: sp, kxPub: kx, relayId: relayId.bytes, now: now) else { continue }
            out.insert(d.deviceId)
        }
        return out
    }

    /// An owner's half of a self-revocation (2.7): the relay reported `pendingRotation`. Only a device that proves it left (`confirmedLeavers`) is acted on: its
    /// subtree is written to the chain and the new key is made for everyone this device trusts and that is still active. A device the relay merely flags revoked
    /// is left alone (not revoked, no rotation, `unconfirmedRevocations` lists it for the user). Returns false when there was nothing to do (nobody proven, another
    /// owner got there first, or this device is not an owner). A rotation another owner made is caught up with `refreshVaultKey`; the vault epoch on the relay must
    /// match this device's before it can add one.
    @discardableResult
    func completePendingRotation(now: Date = Date()) throws -> Bool {
        guard config.role == .owner else { return false }
        var list = try api.devices()
        if list.vaultEpoch > keyring.epoch {
            try updateTrust(list.devices)
            try refreshVaultKey()
            list = try api.devices()
        }
        try updateTrust(list.devices)
        guard list.vaultEpoch == keyring.epoch else { return false }
        let leavers = confirmedLeavers(in: list.devices, now: now)
        guard !leavers.isEmpty else { return false }
        // the leavers and the devices that were trusted only through them are revoked for good; a device that vanished from the list or is listed twice is
        // untrusted for this computation only, and a device the relay flagged without a declaration is not in here at all
        try markRevoked(all: withSubtrees(of: leavers, devices: list.devices))
        return try rotate(after: leavers.sorted()[0], devices: list.devices)
    }

    /// The owner's explicit decision to treat a device the relay reports as revoked as revoked (the Devices page, 2.7). It and its subtree go into the chain; when
    /// the relay is waiting for a rotation one is made now, otherwise the chain carries the ids with the next rotation. Throws when the relay's list does not show
    /// `id` as revoked and not yet confirmed (nothing to confirm), or this device is not an owner.
    func confirmRevocation(of id: String) throws {
        guard config.role == .owner else { throw PairingError.approverNotOwner }
        var list = try api.devices()
        if list.vaultEpoch > keyring.epoch {
            try updateTrust(list.devices)
            try refreshVaultKey()
            list = try api.devices()
        }
        try updateTrust(list.devices)
        guard unconfirmedRevocations(among: list.devices).contains(id) else { throw VaultError.unattested }
        try markRevoked(all: withSubtrees(of: [id], devices: list.devices))
        guard list.vaultEpoch == keyring.epoch else { return }
        _ = try rotate(after: id, devices: list.devices)
    }

    /// The new key for everyone trusted and active, signed by this device with `revoked` as the device that caused it. False when the relay had no rotation to take.
    private func rotate(after revoked: String, devices: [DeviceRecord]) throws -> Bool {
        guard let previous = vaultDigest else { throw VaultError.unattested }
        let (key, rotation, digest) = try VaultRotator.rotate(currentEpoch: keyring.epoch, previousDigest: previous, remaining: try rotationRecipients(from: devices, excluding: revoked),
                                                              relayId: relayId.bytes, signer: identity, revoked: revoked, revokedSet: chainRevoked)
        do { try api.rotateVault(rotation) } catch let e as RelayAPIError where e.code == "vault_conflict" {
            // nothing pending any more, or another owner rotated first
            try? refreshVaultKey()
            return false
        }
        carrySharedPrefs()
        try keyring.install(key, epoch: rotation.epoch, digest: digest, issuer: identity.deviceId)
        return true
    }

    /// Who gets the new vault key: only devices this device trusts (never a record the relay merely listed), minus the revoked one, and only when the
    /// listed keys hash to the device id, so the relay cannot slip its own key in under someone's name.
    func rotationRecipients(from devices: [DeviceRecord], excluding target: String) throws -> [DevicePublicKeys] {
        try updateTrust(devices)
        let trusted = trustedDevices
        return try devices.filter { $0.revoked != true && $0.deviceId != target && trusted.contains($0.deviceId) }.map { d in
            guard let sp = Base64URL.decode(d.signPub), let kx = Base64URL.decode(d.kxPub), DeviceIdentity.deviceId(signPub: sp, kxPub: kx) == d.deviceId else { throw VaultError.badWrap }
            return DevicePublicKeys(deviceId: d.deviceId, kxPub: kx)
        }
    }

    /// After `{t:"vault"}` or a newer `vaultEpoch` in a status reply: catch up one epoch at a time. Each wrap is installed only when it is for exactly the next
    /// epoch, a trusted owner signed it (`VaultAttestation`: relay, epoch, recipient, wrap and the chain digest), and its chain links to the epoch this device holds:
    /// `chain.prev` must be this device's digest, so the relay cannot skip an epoch or show another history. The signer qualifies from local data only: a verified
    /// owner that is not in `chainRevoked`, not in the chain's revoked set and not the device the rotation revokes. The chain's revoked set is merged into `chainRevoked`
    /// before the key is installed. Otherwise the relay could wrap a key it knows, or let a revoked owner sign once more by listing it as unrevoked.
    func refreshVaultKey() throws {
        while true {
            let target = try api.devices().vaultEpoch
            guard target > keyring.epoch else { setMissedRotation(false); return }
            let next = keyring.epoch + 1
            let w: VaultWrapReply
            // the relay is at a newer epoch and has no wrap for this device: it was not given the new key (it was left out of a rotation, or the relay flagged it and
            // dropped it). It cannot catch up by itself and has to be paired again; the UI and the agent log say so instead of failing silently
            do { w = try api.vaultWrap(epoch: next) } catch let e as RelayAPIError where e.code == "not_found" { setMissedRotation(true); throw e }
            guard w.epoch == next else { throw VaultError.unattested }
            let list = try api.devices()
            try updateTrust(list.devices)
            guard let previous = vaultDigest, let chain = w.chain, Base64URL.decode(chain.prev) == previous, chain.revokedSet.allSatisfy(DeviceIdentity.isCanonical),
                  w.revoked.map({ chain.revokedSet.contains($0) }) ?? true,
                  let digest = try? VaultChain.digest(relayId: relayId.bytes, epoch: w.epoch, prev: previous, revoked: w.revoked, revokedSet: chain.revokedSet),
                  let signerId = w.signer, let sig = w.sig, isTrustedOwner(signerId), signerId != w.revoked, !chainRevoked.contains(signerId), !chain.revokedSet.contains(signerId),
                  let signer = list.devices.first(where: { $0.deviceId == signerId }),
                  let signPub = Base64URL.decode(signer.signPub), let kx = Base64URL.decode(signer.kxPub),
                  DeviceIdentity.deviceId(signPub: signPub, kxPub: kx) == signerId, let wrap = Base64URL.decode(w.wrap),
                  VaultAttestation.verify(signature: sig, signerSignPub: signPub, relayId: relayId.bytes, epoch: w.epoch, recipientId: identity.deviceIdBytes, digest: digest, wrap: wrap)
            else { throw VaultError.unattested }
            let key = try VaultWrap.unwrap(wrap, identity: identity, relayId: relayId.bytes, epoch: w.epoch)
            try markRevoked(all: withSubtrees(of: Set(chain.revokedSet).subtracting(chainRevoked), devices: list.devices).union(chain.revokedSet))
            carrySharedPrefs()
            try keyring.install(key, epoch: w.epoch, digest: digest, issuer: signerId)
            setMissedRotation(false)
        }
    }
}
