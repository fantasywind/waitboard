import Foundation
import LilasIPC

/// Backs `config.get` and `config.set`. Without one the two methods answer
/// method-not-found.
public protocol ConfigProvider: Sendable {
    func get(keys: [String]?) throws -> [String: IPCScalar]
    func set(values: [String: IPCScalar]) throws -> [String: IPCScalar]
}
