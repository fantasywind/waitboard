// The app's side of the relay manager that lives in WaitBoardRelay: observable model, key store choice, controller as host.
import Combine
import Foundation
import os
import WaitBoardCore
import WaitBoardRelay

/// `RelayModel` for SwiftUI: every change announces itself through `objectWillChange`, like `@Published` did.
final class RelayViewModel: RelayModel, ObservableObject {
    override init() {
        super.init()
        onWillChange = { [unowned self] in objectWillChange.send() }
    }
}

/// The identity file once the relay has been moved to the background service (or with `WB_KEYSTORE=file`), the Keychain until then.
func makeRelayKeyStore() -> KeyStore {
    switch RelayKeyStoreChoice.kind() {
    case .file: return (try? RelayKeyStoreChoice.fileStore()) ?? FileKeyStore(path: RelayPaths.identity())
    case .keychain: return makeKeychainRelayStore()
    }
}

/// The login Keychain copy of the identity: what 0.7.0 and earlier used, and where a hand over to the agent reads it from (only this app's signature may, without a prompt).
/// These are the app's own items, so the app may let the system ask about them; the agent's items are never opened with a dialog (`KeychainInteraction.never`).
func makeKeychainRelayStore() -> KeyStore { KeychainKeyStore(service: Defaults.keychainPrefix() + "WaitBoard Relay", interaction: .allowed) }

extension Controller: RelayHosting {
    func activeWaitRequests() -> [WaitRequest] { requests.loadActive() }
    func deliver(_ notices: [Notice]) { notifier.deliver(notices) }
}

/// The app asks the system about its own Keychain items (`.allowed`), so a dialog can be the app's. Every such call writes a line first, to `os_log` (subsystem
/// `com.waitboard`, category `keychain`) and to `keychain.log` next to the other logs, so a dialog on screen can be matched to the call that raised it.
func installKeychainAccessLog() {
    let logger = Logger(subsystem: "com.waitboard", category: "keychain")
    KeychainAccessLog.sink = { line in
        logger.notice("\(line, privacy: .public)")
        UsageLog.append(ISO8601DateFormatter().string(from: Date()) + " " + line, to: Paths.logDir + "/keychain.log")
    }
}
