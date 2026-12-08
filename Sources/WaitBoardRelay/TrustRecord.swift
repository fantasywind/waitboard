// The one persisted trust record: the enrollment roots (this device, the approver whose fingerprint was checked, the ids it vouched for) and every device
// this device has seen revoked, bound to one relay and one device. Derived trust is never stored; it is recomputed from signed approvals.
import Foundation

struct TrustRecord: Codable, Equatable {
    var version = 2
    var relayId: String
    var deviceId: String
    var seeds: [String: DeviceRole]
    var revoked: [String]

    static let name = "trust"

    /// Nil when nothing was stored yet. Throws for a record that cannot be read, is of an older format, or belongs to another relay or device:
    /// the session must not start with a smaller revoked set or someone else's roots.
    static func load(from store: KeyStore, relayId: String, deviceId: String) throws -> TrustRecord? {
        // the first format (a `localRevoked` list and a plain id-to-role table) is refused rather than guessed at: pair again
        if try store.read("localRevoked") != nil { throw EnrollmentError.legacyTrustRecord }
        guard let data = try store.read(name) else { return nil }
        guard let record = try? JSONDecoder().decode(TrustRecord.self, from: data) else {
            if (try? JSONDecoder().decode([String: String].self, from: data)) != nil { throw EnrollmentError.legacyTrustRecord }
            throw EnrollmentError.corruptTrustRecord
        }
        guard record.version == 2 else { throw EnrollmentError.legacyTrustRecord }
        guard record.relayId == relayId, record.deviceId == deviceId else { throw EnrollmentError.trustRecordMismatch }
        return record
    }

    func save(to store: KeyStore) throws { try store.write(Self.name, JSONEncoder().encode(self)) }
}
