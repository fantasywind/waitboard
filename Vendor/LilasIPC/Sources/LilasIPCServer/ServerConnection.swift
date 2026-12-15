import Darwin
import Foundation
import LilasIPC

/// One accepted connection: its descriptor, who the caller is, and its
/// subscriptions. Reading happens on the connection's own thread; writes (a
/// response, a pushed event) are serialized by `writeLock`.
final class ServerConnection: @unchecked Sendable {
    let id: Int
    let fd: Int32
    let identity: IPCServer.PeerIdentity

    private struct Subscription {
        let id: String
        let types: Set<String>?
        let minimum: Severity
        var ready = false
        var dropped = 0
    }

    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var closed = false
    private var peerResolved = false
    private var peer: VerifiedPeer?
    private var subscriptions: [Subscription] = []
    private var gapCounter = 0

    init(id: Int, fd: Int32, identity: IPCServer.PeerIdentity) {
        self.id = id
        self.fd = fd
        self.identity = identity
    }

    var hasSubscriptions: Bool { stateLock.withLock { !subscriptions.isEmpty } }

    /// Runs `resolve` once and caches the answer for the connection's life.
    func resolvedPeer(_ resolve: () -> VerifiedPeer?) -> VerifiedPeer? {
        stateLock.withLock {
            if !peerResolved {
                peer = resolve()
                peerResolved = true
            }
            return peer
        }
    }

    func interrupt() { shutdown(fd, SHUT_RDWR) }

    func close() {
        let first: Bool = stateLock.withLock {
            defer { closed = true }
            return !closed
        }
        if first { Darwin.close(fd) }
    }

    // MARK: - Writing

    @discardableResult
    func sendLine(_ line: Data, timeoutMs: Int) -> Bool {
        writeLock.withLock { writeLocked(line + Data([UInt8(ascii: "\n")]), timeoutMs: timeoutMs) }
    }

    private func writeLocked(_ data: Data, timeoutMs: Int) -> Bool {
        if stateLock.withLock({ closed }) { return false }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(max(timeoutMs, 0)) * 1_000_000
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            guard written < 0, errno == EAGAIN || errno == EINTR else { return false }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                // A partly written line would corrupt the stream: cut the connection.
                if offset > 0 { shutdown(fd, SHUT_RDWR) }
                return false
            }
            var poller = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            _ = poll(&poller, 1, Int32(min((deadline - now) / 1_000_000 + 1, 1000)))
        }
        return true
    }

    // MARK: - Subscriptions

    func addSubscription(id: String, types: Set<String>?, minimum: Severity, limit: Int) -> Bool {
        stateLock.withLock {
            guard subscriptions.count < limit else { return false }
            subscriptions.append(Subscription(id: id, types: types, minimum: minimum))
            return true
        }
    }

    func markSubscriptionsReady() {
        stateLock.withLock {
            for index in subscriptions.indices { subscriptions[index].ready = true }
        }
    }

    /// Pushes `event` to each matching, acknowledged subscription; returns how
    /// many received it. A subscription that missed events first gets one
    /// `gap` marker so the client knows to resync.
    func deliver(_ event: Event, timeoutMs: Int) -> Int {
        let targets: [String] = stateLock.withLock {
            subscriptions.filter {
                $0.ready && ($0.types?.contains(event.type) ?? true) && event.severity >= $0.minimum
            }.map(\.id)
        }
        var delivered = 0
        for subscription in targets {
            let dropped = stateLock.withLock { subscriptions.first { $0.id == subscription }?.dropped ?? 0 }
            if dropped > 0 {
                let marker = stateLock.withLock { () -> Event in
                    gapCounter += 1
                    return Event(
                        id: "gap-\(id)-\(gapCounter)", source: "ipc", type: "gap", severity: .info,
                        title: "Events dropped", body: "dropped \(dropped) events", ts: Date().timeIntervalSince1970
                    )
                }
                guard push(marker, to: subscription, timeoutMs: timeoutMs) else {
                    note(dropped: 1, for: subscription)
                    continue
                }
                stateLock.withLock {
                    if let index = subscriptions.firstIndex(where: { $0.id == subscription }) {
                        subscriptions[index].dropped = 0
                    }
                }
            }
            if push(event, to: subscription, timeoutMs: timeoutMs) {
                delivered += 1
            } else {
                note(dropped: 1, for: subscription)
            }
        }
        return delivered
    }

    private func note(dropped: Int, for subscription: String) {
        stateLock.withLock {
            if let index = subscriptions.firstIndex(where: { $0.id == subscription }) {
                subscriptions[index].dropped += dropped
            }
        }
    }

    private func push(_ event: Event, to subscription: String, timeoutMs: Int) -> Bool {
        let notification = EventNotification(params: .init(subscription: subscription, event: event))
        guard let line = try? JSONEncoder().encode(notification) else { return false }
        return sendLine(line, timeoutMs: timeoutMs)
    }
}
