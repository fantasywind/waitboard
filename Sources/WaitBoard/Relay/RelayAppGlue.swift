// The app's side of the relay manager that lives in WaitBoardRelay: observable model, key store choice, controller as host.
import Combine
import Foundation
import WaitBoardCore
import WaitBoardRelay

/// `RelayModel` for SwiftUI: every change announces itself through `objectWillChange`, like `@Published` did.
final class RelayViewModel: RelayModel, ObservableObject {
    override init() {
        super.init()
        onWillChange = { [unowned self] in objectWillChange.send() }
    }
}

func makeRelayKeyStore() -> KeyStore {
    if ProcessInfo.processInfo.environment["WB_KEYSTORE"] == "file" { return FileKeyStore(path: Paths.dataDir + "/relay-identity.json") }
    return KeychainKeyStore(service: Defaults.keychainPrefix() + "WaitBoard Relay")
}

extension Controller: RelayHosting {
    func activeWaitRequests() -> [WaitRequest] { requests.loadActive() }
    func deliver(_ notices: [Notice]) { notifier.deliver(notices) }
}
