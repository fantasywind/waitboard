// The encrypted object format (DESIGN 3.4): a 96 byte clear header, a ChaCha20-Poly1305 body under a per-object key, a 16 byte tag.
import Foundation
import Crypto
import WaitBoardCore

public enum ObjectType: UInt8, Codable, CaseIterable {
    case view = 1, handoff = 2, event = 3, manifest = 4, waitRequest = 5, sharedPrefs = 6, deviceMeta = 7, deviceStatus = 8, secret = 9

    /// Types that only the current lease holder may produce.
    public var leaseBound: Bool { self == .view || self == .handoff || self == .event }
    /// Padded to a multiple of 1 KiB so sizes reveal less.
    public var padded: Bool { self == .view || self == .handoff || self == .event }
}

public struct EnvelopeHeader: Equatable {
    public static let size = 96
    public static let tagSize = 16
    public static let magic = Data("WBE1".utf8)
    public static let compressedFlag: UInt8 = 1
    public static let paddedFlag: UInt8 = 2

    public var version: UInt8 = 1
    public var type: ObjectType
    public var flags: UInt8
    public var vaultEpoch: UInt32
    public var leaseEpoch: UInt64
    public var seq: UInt64
    public var sender: Data          // 16 raw bytes
    public var createdAt: Int64      // unix ms, sender clock
    public var keySalt: Data         // 32
    public var nonce: Data           // 12

    public var senderId: String { Base32.encode(sender) }

    func encode() -> Data {
        var d = Self.magic
        d.append(version); d.append(type.rawValue); d.append(flags); d.append(0)
        d.appendU32(vaultEpoch); d.appendU64(leaseEpoch); d.appendU64(seq)
        d.append(sender); d.appendU64(UInt64(bitPattern: createdAt)); d.append(keySalt); d.append(nonce)
        return d
    }
}

public enum EnvelopeError: Error, Equatable {
    case malformed, unsupportedVersion, unknownType, unknownVaultEpoch(UInt32), authentication, payload
    case staleSequence, notHolder, untrustedSender, wrongType, futureDated, notTarget, outOfRange
}

/// What the envelope is bound to besides the header: the relay and the object's storage id (so the relay cannot swap objects).
public struct EnvelopeContext {
    public var relayId: Data    // 16 raw bytes
    public var objectId: String
    public init(relayId: Data, objectId: String) { self.relayId = relayId; self.objectId = objectId }
}

public struct OpenedEnvelope {
    public let header: EnvelopeHeader
    public let plaintext: Data
}

public enum Envelope {
    static func objectKey(vaultKey: Data, salt: Data, type: ObjectType, relayId: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: vaultKey), salt: salt, info: Data("wb/v1/obj".utf8) + Data([type.rawValue]) + relayId, outputByteCount: 32)
    }

    static func aad(header: Data, context: EnvelopeContext) -> Data { header + context.relayId + Data(context.objectId.utf8) }

    /// Bytes larger than this are deflated before sealing.
    public static let compressAbove = 1024
    public static let padUnit = 1024

    /// Seal a plaintext. `salt` and `nonce` are injectable for test vectors only.
    public static func seal(plaintext: Data, type: ObjectType, vaultEpoch: UInt32, vaultKey: Data, leaseEpoch: UInt64 = 0, seq: UInt64 = 0,
                            sender: Data, createdAt: Date = Date(), context: EnvelopeContext, salt: Data? = nil, nonce: Data? = nil) throws -> Data {
        var flags: UInt8 = 0
        var body = plaintext
        if body.count > compressAbove {
            let packed = try Deflate.compress(body)
            if packed.count < body.count { body = packed; flags |= EnvelopeHeader.compressedFlag }
        }
        if type.padded {
            // zero padding, then the u32 length of what was padded, so the total is a multiple of the pad unit
            let withLength = body.count + 4
            let total = (withLength + padUnit - 1) / padUnit * padUnit
            var padded = body
            padded.append(Data(count: total - withLength))
            padded.appendU32(UInt32(body.count))
            body = padded
            flags |= EnvelopeHeader.paddedFlag
        }
        let header = EnvelopeHeader(type: type, flags: flags, vaultEpoch: vaultEpoch, leaseEpoch: leaseEpoch, seq: seq, sender: sender,
                                    createdAt: Int64((createdAt.timeIntervalSince1970 * 1000).rounded()),
                                    keySalt: salt ?? Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
                                    nonce: nonce ?? Data((0..<12).map { _ in UInt8.random(in: 0...255) }))
        let headerBytes = header.encode()
        let key = objectKey(vaultKey: vaultKey, salt: header.keySalt, type: type, relayId: context.relayId)
        let box = try ChaChaPoly.seal(body, using: key, nonce: try ChaChaPoly.Nonce(data: header.nonce), authenticating: aad(header: headerBytes, context: context))
        return headerBytes + box.ciphertext + box.tag
    }

    /// Parse the clear header only (what the relay looks at, and what a receiver checks before decrypting).
    public static func parseHeader(_ data: Data) throws -> EnvelopeHeader {
        let d = Data(data)
        guard d.count >= EnvelopeHeader.size + EnvelopeHeader.tagSize, d.prefix(4) == EnvelopeHeader.magic else { throw EnvelopeError.malformed }
        guard d[4] == 1 else { throw EnvelopeError.unsupportedVersion }
        guard let type = ObjectType(rawValue: d[5]) else { throw EnvelopeError.unknownType }
        guard d[7] == 0 else { throw EnvelopeError.malformed }
        return EnvelopeHeader(version: d[4], type: type, flags: d[6], vaultEpoch: d.u32be(at: 8), leaseEpoch: d.u64be(at: 12), seq: d.u64be(at: 20),
                              sender: d.subdata(in: 28..<44), createdAt: Int64(bitPattern: d.u64be(at: 44)),
                              keySalt: d.subdata(in: 52..<84), nonce: d.subdata(in: 84..<96))
    }

    public static func open(_ data: Data, vaultKey: (UInt32) -> Data?, context: EnvelopeContext) throws -> OpenedEnvelope {
        let d = Data(data)
        let header = try parseHeader(d)
        guard let vk = vaultKey(header.vaultEpoch) else { throw EnvelopeError.unknownVaultEpoch(header.vaultEpoch) }
        let key = objectKey(vaultKey: vk, salt: header.keySalt, type: header.type, relayId: context.relayId)
        let cipher = d.subdata(in: EnvelopeHeader.size..<(d.count - EnvelopeHeader.tagSize))
        let tag = d.subdata(in: (d.count - EnvelopeHeader.tagSize)..<d.count)
        var plain: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: try ChaChaPoly.Nonce(data: header.nonce), ciphertext: cipher, tag: tag)
            plain = try ChaChaPoly.open(box, using: key, authenticating: aad(header: d.prefix(EnvelopeHeader.size), context: context))
        } catch { throw EnvelopeError.authentication }
        if header.flags & EnvelopeHeader.paddedFlag != 0 {
            guard plain.count >= 4 else { throw EnvelopeError.payload }
            let n = Int(plain.u32be(at: plain.count - 4))
            guard n <= plain.count - 4 else { throw EnvelopeError.payload }
            plain = plain.prefix(n)
        }
        if header.flags & EnvelopeHeader.compressedFlag != 0 {
            do { plain = try Deflate.decompress(Data(plain)) } catch { throw EnvelopeError.payload }
        }
        return OpenedEnvelope(header: header, plaintext: Data(plain))
    }
}

/// `{schema, body}`: every object's plaintext is a versioned Codable struct; readers ignore unknown fields.
public struct ObjectBody<T: Codable>: Codable {
    public var schema: Int
    public var body: T
    public init(schema: Int, body: T) { self.schema = schema; self.body = body }
}

private struct SchemaProbe: Decodable { let schema: Int }

public enum ObjectCodec {
    /// The JSON bytes of `{schema, body}` (ISO 8601 dates, sorted keys).
    public static func encode<T: Codable>(_ body: T, schema: Int) throws -> Data { try WaitJSON.encoder.encode(ObjectBody(schema: schema, body: body)) }

    /// A body whose schema is newer than `supported` is `nil`: the reader ignores it instead of misreading it.
    public static func decode<T: Codable>(_ type: T.Type, from plaintext: Data, supportedSchema: Int) throws -> T? {
        let probe = try WaitJSON.decoder.decode(SchemaProbe.self, from: plaintext)
        guard probe.schema <= supportedSchema else { return nil }
        return try WaitJSON.decoder.decode(ObjectBody<T>.self, from: plaintext).body
    }
}

/// What a receiver checks besides the tag (3.4): newer than the last applied `(vaultEpoch, leaseEpoch, seq)`, sent by the holder, from a trusted device. With a
/// store the last applied values survive a restart, so a relay cannot roll a device back once by replaying an older object after it restarts. Objects that are
/// not lease bound (manifest, deviceMeta, sharedPrefs) must not go back either: a `seq` below the highest one seen from that sender in the same vault epoch is
/// refused (equal is the same object read again).
///
/// Only the current vault epoch is accepted, for every type and without exception. The envelope is only symmetrically authenticated, so a device that was
/// revoked and keeps the key of the epoch before can forge any `sender`; a handoff of the previous epoch would let it feed a new holder invented state. A
/// handoff sealed just before a rotation is therefore not read after it: the first holder of a new epoch starts cold (DESIGN 6.4). A view or handoff is ordered
/// by `(vaultEpoch, leaseEpoch, seq)`, one record per type, so an object of an older epoch can never be replayed once a newer one was applied. A `seq` that is a
/// millisecond clock (manifest, deviceMeta, sharedPrefs, waitRequest) may not run more than a day ahead of this device's clock and is refused before anything is recorded.
public final class EnvelopeReceiver {
    /// The stored format. A record of any other version is refused (no migration: pair again).
    static let recordVersion = 3

    private struct Saved: Codable {
        var version: Int?
        var relayId: String
        var last: [String: [UInt64]] = [:]      // type -> [vaultEpoch, leaseEpoch, seq]
        var floor: [String: UInt64] = [:]       // "epoch:type:sender" -> seq
    }

    private struct Mark: Equatable { var epoch: UInt32; var lease: UInt64; var seq: UInt64
        static func < (a: Mark, b: Mark) -> Bool { (a.epoch, a.lease, a.seq) < (b.epoch, b.lease, b.seq) } }

    /// How far a clock-based `seq` may run ahead of this device's clock.
    public static let maxSeqAhead: TimeInterval = 86400

    private var last: [ObjectType: Mark] = [:]
    private var floor: [String: UInt64] = [:]
    private let lock = NSLock()
    private let store: KeyStore?
    private let relayId: String
    public static let storeName = "receiver"

    /// A record that is there but cannot be read stops the session (it would start with nothing to compare against); one for another relay is ignored. So does
    /// one of another version (an older format, or one written before the receiving side limited what it records) and one with a value no honest receiver could have
    /// written: a lease epoch or counter above `maxCounter` (independent of any clock), or a clock-based floor more than `loadSlack` ahead of this device's clock
    /// (generous, so a clock set back by days still starts). Neither is migrated or forgotten: the device pairs again (`EnrollmentError.legacyReceiverRecord`).
    public init(store: KeyStore? = nil, relayId: String = "", now: Date = Date()) throws {
        self.store = store; self.relayId = relayId
        guard let store, let data = try store.read(Self.storeName) else { return }
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { throw EnrollmentError.corruptTrustRecord }
        guard saved.relayId == relayId else { return }
        guard saved.version == Self.recordVersion else { throw EnrollmentError.legacyReceiverRecord }
        let floorLimit = Self.ms(now, plus: Self.loadSlack)
        for (k, v) in saved.last {
            guard let t = UInt8(k).flatMap(ObjectType.init(rawValue:)), v.count == 3, v[0] <= UInt64(UInt32.max), v[1] <= Self.maxCounter, v[2] <= Self.maxCounter else { throw EnrollmentError.legacyReceiverRecord }
            last[t] = Mark(epoch: UInt32(v[0]), lease: v[1], seq: v[2])
        }
        for (k, v) in saved.floor {
            guard k.split(separator: ":", maxSplits: 2).count == 3, v <= floorLimit else { throw EnrollmentError.legacyReceiverRecord }
            floor[k] = v
        }
    }

    /// How far ahead of the clock a stored floor may be on load. Much more than `maxSeqAhead` (what may be recorded when receiving): the clock may have been set back.
    public static let loadSlack: TimeInterval = 30 * 86400

    /// A lease epoch and a counter `seq` (view, handoff) are small numbers; anything above this is not from an honest device and is not recorded.
    public static let maxCounter: UInt64 = 1 << 40

    private static func ms(_ now: Date, plus: TimeInterval) -> UInt64 { UInt64(max(0, (now.timeIntervalSince1970 + plus) * 1000)) }
    private static func ceiling(now: Date) -> UInt64 { ms(now, plus: maxSeqAhead) }

    /// `currentEpoch`: the vault epoch this device holds. When given, every type must be sealed under it.
    public func check(_ header: EnvelopeHeader, holder: String?, trusted: Set<String>, currentEpoch: UInt32? = nil) throws {
        guard trusted.contains(header.senderId) else { throw EnvelopeError.untrustedSender }
        // views and handoffs come from the current holder. An event may be read long after its holder changed (catch-up, 7.6), so it only needs a trusted
        // sender; the relay already refused it unless the sender held the lease when it was posted.
        if header.type == .view || header.type == .handoff { guard header.senderId == holder else { throw EnvelopeError.notHolder } }
        lock.lock(); defer { lock.unlock() }
        if let currentEpoch, header.vaultEpoch != currentEpoch { throw EnvelopeError.unknownVaultEpoch(header.vaultEpoch) }
        guard header.type == .view || header.type == .handoff else { return }
        guard header.leaseEpoch <= Self.maxCounter, header.seq <= Self.maxCounter else { throw EnvelopeError.outOfRange }
        if let l = last[header.type], !(l < Mark(epoch: header.vaultEpoch, lease: header.leaseEpoch, seq: header.seq)) { throw EnvelopeError.staleSequence }
    }

    /// The highest lease epoch recorded for a view or a handoff sealed under `vaultEpoch`; nil when there is none (a new vault epoch starts over).
    public func leaseEpochFloor(vaultEpoch: UInt32) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        return [ObjectType.view, .handoff].compactMap { last[$0] }.filter { $0.epoch == vaultEpoch }.map(\.lease).max()
    }

    /// Record an applied view or handoff. A failed write throws and records nothing.
    public func applied(_ header: EnvelopeHeader) throws {
        guard header.leaseEpoch <= Self.maxCounter, header.seq <= Self.maxCounter else { throw EnvelopeError.outOfRange }
        lock.lock(); defer { lock.unlock() }
        let before = last[header.type]
        last[header.type] = Mark(epoch: header.vaultEpoch, lease: header.leaseEpoch, seq: header.seq)
        do { try persist() } catch { last[header.type] = before; throw error }
    }

    /// Manifest, deviceMeta and sharedPrefs: sealed under the current vault epoch, a `seq` that is not ahead of the clock by more than `maxSeqAhead`, and not
    /// older than the newest one seen from this sender. Records the new high-water mark; a refused object records nothing.
    public func acceptNotOlder(_ header: EnvelopeHeader, currentEpoch: UInt32? = nil, now: Date = Date(), rejectEqual: Bool = false) throws {
        if let currentEpoch, header.vaultEpoch != currentEpoch { throw EnvelopeError.unknownVaultEpoch(header.vaultEpoch) }
        guard header.seq <= Self.ceiling(now: now) else { throw EnvelopeError.futureDated }
        let key = "\(header.vaultEpoch):\(header.type.rawValue):\(header.senderId)"
        lock.lock(); defer { lock.unlock() }
        let before = floor[key]
        if let f = before, header.seq < f || (rejectEqual && header.seq == f) { throw EnvelopeError.staleSequence }
        guard before != header.seq else { return }
        floor[key] = header.seq
        do { try persist() } catch { floor[key] = before; throw error }
    }

    private func persist() throws {
        guard let store else { return }
        var saved = Saved(version: Self.recordVersion, relayId: relayId, floor: floor)
        for (t, m) in last { saved.last[String(t.rawValue)] = [UInt64(m.epoch), m.lease, m.seq] }
        try store.write(Self.storeName, try JSONEncoder().encode(saved))
    }
}
