// The vault key: ECIES style wraps for each device (DESIGN 2.6), the keyring a device keeps, and rotation on revocation (2.7).
import Foundation
import Crypto

public enum VaultError: Error, Equatable { case badWrap, wrongRecipient, noKey, unattested }

public enum VaultWrap {
    static func info(relayId: Data, recipientId: Data, epoch: UInt32) -> Data { Data("wb/v1/wrap".utf8) + relayId + recipientId + u32beBytes(epoch) }

    /// ECIES: `0x01 || eph.pub (32) || nonce (12) || ciphertext || tag (16)`; for a 32 byte vault key that is 93 bytes.
    /// `ephemeral` and `nonce` are injectable for test vectors only.
    public static func seal(_ plaintext: Data, recipientKx: Data, recipientId: Data, epoch: UInt32, relayId: Data,
                            ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws -> Data {
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientKx)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer)
        let ephPub = ephemeral.publicKey.rawRepresentation
        let inf = info(relayId: relayId, recipientId: recipientId, epoch: epoch)
        let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephPub + recipientKx, sharedInfo: inf, outputByteCount: 32)
        let n = nonce ?? Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: try ChaChaPoly.Nonce(data: n), authenticating: inf)
        return Data([0x01]) + ephPub + n + box.ciphertext + box.tag
    }

    public static func open(_ sealed: Data, identity: DeviceIdentity, relayId: Data, epoch: UInt32) throws -> Data {
        let w = Data(sealed)
        guard w.count >= 1 + 32 + 12 + 16, w[0] == 0x01 else { throw VaultError.badWrap }
        let ephPub = w.subdata(in: 1..<33), nonce = w.subdata(in: 33..<45), ct = w.subdata(in: 45..<(w.count - 16)), tag = w.subdata(in: (w.count - 16)..<w.count)
        do {
            let shared = try identity.kxKey.sharedSecretFromKeyAgreement(with: try .init(rawRepresentation: ephPub))
            let inf = info(relayId: relayId, recipientId: identity.deviceIdBytes, epoch: epoch)
            let key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephPub + identity.kxPub, sharedInfo: inf, outputByteCount: 32)
            let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: nonce), ciphertext: ct, tag: tag)
            return try ChaChaPoly.open(box, using: key, authenticating: inf)
        } catch { throw VaultError.wrongRecipient }
    }

    public static func wrap(vaultKey: Data, recipientKx: Data, recipientId: Data, epoch: UInt32, relayId: Data,
                            ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(), nonce: Data? = nil) throws -> Data {
        try seal(vaultKey, recipientKx: recipientKx, recipientId: recipientId, epoch: epoch, relayId: relayId, ephemeral: ephemeral, nonce: nonce)
    }

    public static func unwrap(_ wrap: Data, identity: DeviceIdentity, relayId: Data, epoch: UInt32) throws -> Data {
        guard wrap.count == 93 else { throw VaultError.badWrap }
        return try open(wrap, identity: identity, relayId: relayId, epoch: epoch)
    }

    public static func newVaultKey() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
}

/// The vault key a device holds: the current epoch's, and nothing older. A key of an earlier epoch has no use once every receiver insists on the current epoch
/// (`EnvelopeReceiver.check`), and a revoked device keeps the keys it already had either way, so `install` forgets the previous one at once.
public final class VaultKeyring {
    private var key: Data?
    private var current: UInt32 = 0
    private var currentDigest: Data?
    private var currentIssuer: String?
    private let lock = NSLock()
    private let store: KeyStore?

    /// Loads what the store holds and drops every other epoch's key (and the retirement times an earlier build wrote). A store that cannot be read gives an empty
    /// keyring, which the caller sees as "not enrolled".
    public init(store: KeyStore? = nil) {
        self.store = store
        guard let store, let meta = try? store.read("vault.current"), meta.count == 4 else { return }
        current = meta.u32be(at: 0)
        if let c = try? store.read("vault.chain"), c.count == 48 { currentDigest = Data(c.prefix(32)); currentIssuer = Base32.encode(c.suffix(16)) }
        key = try? store.read("vault.key.\(current)")
        for n in (try? store.names()) ?? [] where n.hasPrefix("vault.key.") && n != "vault.key.\(current)" { try? store.remove(n) }      // best effort: `key(for:)` refuses it either way
        try? store.remove("vault.retired")
    }

    public var epoch: UInt32 { lock.lock(); defer { lock.unlock() }; return current }
    public var hasKey: Bool { lock.lock(); defer { lock.unlock() }; return key != nil }

    /// The key of `epoch`: only the current one.
    public func key(for epoch: UInt32) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return epoch == current ? key : nil
    }

    public var currentKey: Data? { lock.lock(); defer { lock.unlock() }; return key }

    /// The digest of the attestation chain at the current epoch (2.7) and the owner that issued that epoch. Nil for epoch 1 of a device that has not stored them:
    /// the chain then starts at `VaultChain.genesis`.
    public var digest: Data? { lock.lock(); defer { lock.unlock() }; return currentDigest }
    public var issuer: String? { lock.lock(); defer { lock.unlock() }; return currentIssuer }

    /// Install the key of a (new) epoch; the previous key is forgotten. A key of an epoch that is not newer than the current one is stored only when it is the
    /// current one (the same epoch again). The store is written first and the epoch pointer last; a write that fails throws and leaves the keyring as it was.
    public func install(_ key: Data, epoch: UInt32, digest: Data? = nil, issuer: String? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        guard epoch >= current else { return }
        let old = current
        if let store {
            try store.write("vault.key.\(epoch)", key)
            if epoch > current {
                if let d = digest, let i = issuer.flatMap(DeviceIdentity.idBytes(of:)) { try store.write("vault.chain", d + i) } else { try store.remove("vault.chain") }
            }
            try store.write("vault.current", u32beBytes(epoch))
            if old != 0, old != epoch { try? store.remove("vault.key.\(old)") }
        }
        if epoch > current { currentDigest = digest; currentIssuer = issuer }
        self.key = key; current = epoch
    }
}

public struct WrapEntry: Codable, Equatable {
    public var deviceId: String
    public var wrap: String        // base64url
    /// The owner device that made this wrap and its signature over `VaultAttestation.message` (rotations and pairings after the first epoch).
    public var signer: String?
    public var sig: String?
    /// The device whose revocation caused this rotation (covered by the signature), when there is one.
    public var revoked: String?
    /// The link to the previous epoch and every revocation the signer knew of (covered by the signature through the chain digest).
    public var chain: WrapChain?
    public init(deviceId: String, wrap: String, signer: String? = nil, sig: String? = nil, revoked: String? = nil, chain: WrapChain? = nil) {
        self.deviceId = deviceId; self.wrap = wrap; self.signer = signer; self.sig = sig; self.revoked = revoked; self.chain = chain
    }
}

/// What a rotation adds to a wrap so a device can follow the vault history without trusting the relay (DESIGN 2.7): the digest of the epoch before and
/// the cumulative revoked set the signer knew of when it made this epoch.
public struct WrapChain: Codable, Equatable {
    public var prev: String          // base64url, 32 bytes
    public var revokedSet: [String]  // canonical device ids
    public init(prev: String, revokedSet: [String]) { self.prev = prev; self.revokedSet = revokedSet }
}

/// The chain of vault epochs. `digest(e)` covers the digest of epoch e-1, the device whose revocation caused e, and the cumulative revoked set at e. A device that
/// follows the chain from the epoch it knows cannot be shown a history with a revocation left out, and a device joining by pairing starts from the digest the
/// approver signed.
public enum VaultChain {
    /// `SHA-256("WBCHAIN1" || relayId (16) || u32be(epoch) || prev (32) || revokedId (16, zeros when none) || u32be(n) || the n sorted revoked ids (16 each))`
    public static func digest(relayId: Data, epoch: UInt32, prev: Data, revoked: String?, revokedSet: some Sequence<String>) throws -> Data {
        guard prev.count == 32 else { throw VaultError.unattested }
        var rev = Data(count: 16)
        if let r = revoked {
            guard let id = DeviceIdentity.idBytes(of: r) else { throw VaultError.unattested }
            rev = id
        }
        let ids = Array(Set(revokedSet)).sorted()
        var set = Data()
        for i in ids {
            guard let b = DeviceIdentity.idBytes(of: i) else { throw VaultError.unattested }
            set.append(b)
        }
        return Data(SHA256.hash(data: Data("WBCHAIN1".utf8) + relayId + u32beBytes(epoch) + prev + rev + u32beBytes(UInt32(ids.count)) + set))
    }

    /// The digest of epoch 1, the one every device can compute (setup has no signer).
    public static func genesis(relayId: Data) -> Data {
        (try? digest(relayId: relayId, epoch: 1, prev: Data(count: 32), revoked: nil, revokedSet: [String]())) ?? Data(count: 32)
    }
}

/// An owner's signature over one wrap, so a device installs a vault key only when a device it trusts made it: the relay cannot wrap a key of its own
/// under the recipient's public key and hand that out as a rotation.
public enum VaultAttestation {
    /// `"WBVAULT2" || relayId (16) || u32be(epoch) || recipientId (16) || SHA-256(wrap) || chain digest of this epoch (32)`; the digest carries the previous epoch,
    /// the revoked device and the cumulative revoked set (`VaultChain`).
    public static func message(relayId: Data, epoch: UInt32, recipientId: Data, digest: Data, wrap: Data) throws -> Data {
        guard digest.count == 32 else { throw VaultError.unattested }
        return Data("WBVAULT2".utf8) + relayId + u32beBytes(epoch) + recipientId + Data(SHA256.hash(data: wrap)) + digest
    }

    public static func sign(signer: DeviceIdentity, relayId: Data, epoch: UInt32, recipientId: Data, digest: Data, wrap: Data) throws -> String {
        Base64URL.encode(try signer.signKey.signature(for: try message(relayId: relayId, epoch: epoch, recipientId: recipientId, digest: digest, wrap: wrap)))
    }

    public static func verify(signature: String, signerSignPub: Data, relayId: Data, epoch: UInt32, recipientId: Data, digest: Data, wrap: Data) -> Bool {
        guard let sig = Base64URL.decode(signature), let key = StrictEd25519.publicKey(signerSignPub) else { return false }
        guard let m = try? message(relayId: relayId, epoch: epoch, recipientId: recipientId, digest: digest, wrap: wrap) else { return false }
        return key.isValidSignature(sig, for: m)
    }
}

public struct VaultRotation: Codable, Equatable {
    public var epoch: UInt32
    public var wraps: [WrapEntry]
}

public struct DevicePublicKeys: Equatable {
    public var deviceId: String
    public var kxPub: Data
    public init(deviceId: String, kxPub: Data) { self.deviceId = deviceId; self.kxPub = kxPub }
}

public enum VaultRotator {
    /// A new vault key, one epoch up, wrapped for every remaining device (2.7 step 1). `previousDigest` is the chain digest of `currentEpoch`; `revokedSet` is every
    /// revocation the signer knows of (`revoked` is added to it). The caller installs `key` and `digest` in its keyring after the relay accepts.
    public static func rotate(currentEpoch: UInt32, previousDigest: Data, remaining: [DevicePublicKeys], relayId: Data, signer: DeviceIdentity, revoked: String? = nil,
                              revokedSet: Set<String> = []) throws -> (key: Data, rotation: VaultRotation, digest: Data) {
        let key = VaultWrap.newVaultKey()
        let epoch = currentEpoch + 1
        let all = revokedSet.union(revoked.map { [$0] } ?? [])
        let digest = try VaultChain.digest(relayId: relayId, epoch: epoch, prev: previousDigest, revoked: revoked, revokedSet: all)
        let chain = WrapChain(prev: Base64URL.encode(previousDigest), revokedSet: all.sorted())
        let wraps = try remaining.map { d -> WrapEntry in
            guard let id = DeviceIdentity.idBytes(of: d.deviceId) else { throw VaultError.badWrap }
            let wrap = try VaultWrap.wrap(vaultKey: key, recipientKx: d.kxPub, recipientId: id, epoch: epoch, relayId: relayId)
            return WrapEntry(deviceId: d.deviceId, wrap: Base64URL.encode(wrap), signer: signer.deviceId,
                             sig: try VaultAttestation.sign(signer: signer, relayId: relayId, epoch: epoch, recipientId: id, digest: digest, wrap: wrap), revoked: revoked, chain: chain)
        }
        return (key, VaultRotation(epoch: epoch, wraps: wraps), digest)
    }
}
