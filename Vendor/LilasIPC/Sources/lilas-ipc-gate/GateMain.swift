import Darwin
import Foundation
import LilasIPCServer

/// `lilas-ipc-gate`: the signed front program of the Lilas daemon (the daemon side lives in
/// the Lilas CLI).
///
/// Started by the daemon, which passes two inherited descriptors: 3 carries
/// the signing key once, as `{"key":"<hex>"}` (the daemon closes it after the
/// first caller is bound, and the gate never reads it again); 4 is where the
/// gate announces each verified caller. The gate exits when its parent
/// changes (the daemon is gone), so no gate outlives its daemon and no key is
/// reused.
@main
struct GateMain {
    static let keyDescriptor: Int32 = 3
    static let announceDescriptor: Int32 = 4
    nonisolated(unsafe) static var retained: [DispatchSourceSignal] = []

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let config: GateConfig
        do { config = try GateConfig.parse(Array(CommandLine.arguments.dropFirst())) } catch {
            FileHandle.standardError.write(Data("lilas-ipc-gate: bad arguments: \(error)\n".utf8))
            exit(64)
        }
        guard let key = readKey(descriptor: keyDescriptor, timeoutMs: 10_000) else {
            FileHandle.standardError.write(Data("lilas-ipc-gate: no key from the daemon\n".utf8))
            exit(65)
        }
        let front: GateFront
        do {
            front = try GateFront(path: config.listenPath, log: { FileHandle.standardError.write(Data("lilas-ipc-gate: \($0)\n".utf8)) })
        } catch {
            FileHandle.standardError.write(Data("lilas-ipc-gate: cannot listen: \(error)\n".utf8))
            exit(73)
        }
        let upstream = config.upstreamPath
        let announceLock = NSLock()
        let announce: @Sendable (Data) -> Bool = { line in
            announceLock.withLock { GateRelay.writeAll(announceDescriptor, line) }
        }
        let relay = GateRelay(
            verifier: SecCodePeerVerifier(policy: config.policy),
            key: key,
            maxConnections: config.maxConnections,
            announce: announce,
            connectUpstream: { connectUnix(path: upstream) },
            log: { FileHandle.standardError.write(Data("lilas-ipc-gate: \($0)\n".utf8)) }
        )
        _ = announce(GateProof.readyRecord())
        let parent = getppid()
        Thread.detachNewThread {
            // The daemon is gone when this process is handed to another parent.
            while getppid() == parent { sleep(1) }
            unlink(config.listenPath)
            exit(0)
        }
        // The sources must stay referenced for as long as the process runs.
        let terminators = [SIGTERM, SIGINT].map { terminating -> DispatchSourceSignal in
            signal(terminating, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: terminating, queue: .main)
            source.setEventHandler {
                unlink(config.listenPath)
                exit(0)
            }
            source.resume()
            return source
        }
        Self.retained = terminators
        Thread.detachNewThread { front.acceptLoop(relay: relay) }
        dispatchMain()
    }

    /// Reads the first line of the control pipe and returns the key it carries.
    static func readKey(descriptor: Int32, timeoutMs: Int32) -> Data? {
        var line = Data()
        var byte = [UInt8](repeating: 0, count: 1)
        while line.count < 1024 {
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, timeoutMs) > 0 else { return nil }
            guard Darwin.read(descriptor, &byte, 1) == 1 else { return nil }
            if byte[0] == 0x0A { return parseKey(line) }
            line.append(byte[0])
        }
        return nil
    }

    static func parseKey(_ line: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let hex = object["key"] as? String, hex.count >= 32, hex.count % 2 == 0
        else { return nil }
        var data = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}
