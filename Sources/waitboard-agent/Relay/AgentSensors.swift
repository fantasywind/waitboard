// What the Mac reports to the relay election when the agent, not the app, runs the relay (relay DESIGN 4.5): sleep, power, network, thermal state, idle time.
// The same facts as the app's `MacSensors`, without AppKit: the agent has no run loop of its own for NSWorkspace, so sleep comes from IOKit on a dispatch queue.
#if os(macOS)
import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps
import Network
import WaitBoardRelay

// IOKit's message codes are function-like C macros (`iokit_common_msg`), which Swift does not import: sys_iokit | sub_iokit_common | code.
private let kMessageCanSystemSleep: UInt32 = 0xE000_0270
private let kMessageSystemWillSleep: UInt32 = 0xE000_0280
private let kMessageSystemHasPoweredOn: UInt32 = 0xE000_0300

public final class AgentSensors: RelaySensing {
    private let lock = NSLock()
    private var asleep = false
    private var path = NetworkCondition()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "waitboard.agent.sensors")
    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var viewingUntil = Date.distantPast
    private var started = false
    /// The app is looking at this Mac's panel; refreshed by every control poll, and it lapses on its own if the app goes away.
    public static let viewingLease: TimeInterval = 10

    public var githubState: GitHubState = .ok
    public var userAllowsPolling = true
    public var onChange: () -> Void = {}

    public init() {}

    public var viewing: Bool {
        get { lock.lock(); defer { lock.unlock() }; return Date() < viewingUntil }
        set {
            lock.lock(); viewingUntil = newValue ? Date().addingTimeInterval(Self.viewingLease) : .distantPast; lock.unlock()
            onChange()
        }
    }

    public func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in self?.onChange() }
        monitor.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            let iface: NetworkInterface = p.usesInterfaceType(.wifi) ? .wifi : p.usesInterfaceType(.wiredEthernet) ? .ethernet : p.usesInterfaceType(.cellular) ? .cellular : .other
            self.lock.lock(); self.path = NetworkCondition(satisfied: p.status == .satisfied, interface: iface, isExpensive: p.isExpensive, isConstrained: p.isConstrained); self.lock.unlock()
            self.onChange()
        }
        monitor.start(queue: queue)
        registerForSleep()
    }

    /// Gives the OS registrations back (the relay host that owned this object has stopped).
    public func stop() {
        monitor.cancel()
        if notifier != 0 { IODeregisterForSystemPower(&notifier); notifier = 0 }
        if let port = notifyPort { IONotificationPortDestroy(port); notifyPort = nil }
        if rootPort != 0 { IOServiceClose(rootPort); rootPort = 0 }
    }

    private func registerForSleep() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, messageType, argument in
            guard let refcon else { return }
            let me = Unmanaged<AgentSensors>.fromOpaque(refcon).takeUnretainedValue()
            switch messageType {
            case kMessageCanSystemSleep, kMessageSystemWillSleep:
                if messageType == kMessageSystemWillSleep { me.setAsleep(true) }
                IOAllowPowerChange(me.rootPort, Int(bitPattern: argument))      // sleep waits for this answer
            case kMessageSystemHasPoweredOn: me.setAsleep(false)
            default: break
            }
        }
        rootPort = IORegisterForSystemPower(refcon, &notifyPort, callback, &notifier)
        if rootPort != 0, let port = notifyPort { IONotificationPortSetDispatchQueue(port, queue) }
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

    public func conditions() -> DeviceConditions {
        // test hook, as in the app: while this file exists the Mac reports itself asleep
        let simulated = ProcessInfo.processInfo.environment["WB_SIM_ASLEEP_FILE"].map { FileManager.default.fileExists(atPath: $0) } ?? false
        lock.lock(); let asleep = asleep || simulated, net = path, viewing = Date() < viewingUntil; lock.unlock()
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return DeviceConditions(availability: asleep ? .asleep : .available, power: power(), lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                thermalCritical: ProcessInfo.processInfo.thermalState == .critical, network: net, userActive: idle < 120, viewing: viewing,
                                canRunInBackground: true, github: githubState, userAllowsPolling: userAllowsPolling)
    }
}
#endif
