// What this phone reports to the election (relay DESIGN 4.5, 4.6): the app is only a candidate while it is in the foreground. Leaving the foreground makes it
// ineligible (`background`), the lease client then releases the lease with a hand-over and an agent or Mac takes over.
import Foundation
import Network
import WaitBoardRelay

public final class PhoneSensors {
    private let lock = NSLock()
    private var foreground = false
    private var path = NetworkCondition()
    private let monitor = NWPathMonitor()
    public var githubState: GitHubState = .ok
    /// Whether a GitHub token is stored on this phone. Without one the phone cannot poll, so it never stands for the lease (reported as `github_auth`).
    /// Local state only: nothing the relay says changes it.
    public var hasToken = false
    public var userAllowsPolling = true
    public var allowLowData = false
    /// Percent and whether the phone is charging; the app supplies it from UIDevice (nil: unknown, treated as plugged in).
    public var battery: () -> (percent: Int, charging: Bool)? = { nil }
    public var onChange: () -> Void = {}

    public init() {}

    public func start() {
        monitor.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            let iface: NetworkInterface = p.usesInterfaceType(.wifi) ? .wifi : p.usesInterfaceType(.wiredEthernet) ? .ethernet : p.usesInterfaceType(.cellular) ? .cellular : .other
            self.lock.lock(); self.path = NetworkCondition(satisfied: p.status == .satisfied, interface: iface, isExpensive: p.isExpensive, isConstrained: p.isConstrained); self.lock.unlock()
            self.onChange()
        }
        monitor.start(queue: DispatchQueue(label: "waitboard.phone.network"))
    }

    public func stop() { monitor.cancel() }

    public var isForeground: Bool { lock.lock(); defer { lock.unlock() }; return foreground }

    public func setForeground(_ v: Bool) {
        lock.lock(); let changed = foreground != v; foreground = v; lock.unlock()
        if changed { onChange() }
    }

    public func conditions() -> DeviceConditions {
        lock.lock(); let fg = foreground, net = path; lock.unlock()
        let power: PowerSource = battery().map { $0.charging ? .ac : .battery(percent: $0.percent) } ?? .ac
        return DeviceConditions(availability: fg ? .available : .background, power: power, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                thermalCritical: ProcessInfo.processInfo.thermalState == .critical, network: net, userActive: fg, viewing: fg,
                                canRunInBackground: false, github: hasToken ? githubState : .authFailed, userAllowsPolling: userAllowsPolling, allowLowData: allowLowData)
    }
}
