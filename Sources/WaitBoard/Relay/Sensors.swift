// What this Mac reports to the election (relay DESIGN 4.5): power, sleep, network, thermal state and whether somebody is at the keyboard.
import AppKit
import CoreGraphics
import IOKit.ps
import Network
import WaitBoardRelay

final class MacSensors: RelaySensing {
    private let lock = NSLock()
    private var asleep = false
    private var path = NetworkCondition()
    private let monitor = NWPathMonitor()
    private var observers: [NSObjectProtocol] = []
    /// Set by the controller: the panel is open (the Mac has a viewer)
    var viewing: Bool { get { lock.lock(); defer { lock.unlock() }; return _viewing } set { lock.lock(); _viewing = newValue; lock.unlock(); onChange() } }
    private var _viewing = false
    var githubState: GitHubState = .ok
    var userAllowsPolling = true
    var onChange: () -> Void = {}

    func start() {
        let c = NSWorkspace.shared.notificationCenter
        observers.append(c.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in self?.setAsleep(true) })
        observers.append(c.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in self?.setAsleep(false) })
        observers.append(NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in self?.onChange() })
        monitor.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            let iface: NetworkInterface = p.usesInterfaceType(.wifi) ? .wifi : p.usesInterfaceType(.wiredEthernet) ? .ethernet : p.usesInterfaceType(.cellular) ? .cellular : .other
            self.lock.lock(); self.path = NetworkCondition(satisfied: p.status == .satisfied, interface: iface, isExpensive: p.isExpensive, isConstrained: p.isConstrained); self.lock.unlock()
            self.onChange()
        }
        monitor.start(queue: DispatchQueue(label: "waitboard.network"))
    }

    private func setAsleep(_ v: Bool) { lock.lock(); asleep = v; lock.unlock(); onChange() }

    private func power() -> PowerSource {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return .ac }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            if (d[kIOPSPowerSourceStateKey] as? String) == kIOPSBatteryPowerValue {
                let cur = d[kIOPSCurrentCapacityKey] as? Int ?? 100, max = d[kIOPSMaxCapacityKey] as? Int ?? 100
                return .battery(percent: max > 0 ? cur * 100 / max : 100)
            }
        }
        return .ac
    }

    func conditions() -> DeviceConditions {
        // test hook: while this file exists the Mac reports itself asleep (relay end-to-end runs)
        let simulated = ProcessInfo.processInfo.environment["WB_SIM_ASLEEP_FILE"].map { FileManager.default.fileExists(atPath: $0) } ?? false
        lock.lock(); let asleep = asleep || simulated, net = path, viewing = _viewing; lock.unlock()
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return DeviceConditions(availability: asleep ? .asleep : .available, power: power(), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                thermalCritical: ProcessInfo.processInfo.thermalState == .critical, network: net, userActive: idle < 120, viewing: viewing,
                                canRunInBackground: true, github: githubState, userAllowsPolling: userAllowsPolling)
    }
}
