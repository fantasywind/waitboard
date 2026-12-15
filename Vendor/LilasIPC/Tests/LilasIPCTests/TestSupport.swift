import Darwin
import Foundation
import XCTest
@testable import LilasIPC

enum Fixtures {
    static func url(_ name: String) -> URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures").appendingPathComponent(name)
    }

    static func data(_ name: String) throws -> Data {
        try Data(contentsOf: url(name))
    }

    static var names: [String] {
        let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return files.filter { $0.hasSuffix(".json") }.sorted()
    }

    /// The fixture as one compact line, ready to send over the wire.
    static func line(_ name: String) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data(name))
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

/// A private 0700 directory with a short path (sockaddr_un is 104 bytes).
func makeSocketDirectory() throws -> String {
    var template = Array((NSTemporaryDirectory() + "ipc-XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw POSIXError(.EIO) }
    let path = String(cString: template)
    chmod(path, 0o700)
    return path
}

/// One accepted connection on the test server.
final class ServerConnection: @unchecked Sendable {
    let fd: Int32
    private var buffer = Data()

    init(fd: Int32) { self.fd = fd }

    /// Next request line, or nil on EOF.
    func readLine() -> Data? {
        while true {
            if let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
                return line
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<count])
        }
    }

    func write(_ data: Data) {
        var line = data
        line.append(UInt8(ascii: "\n"))
        line.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n <= 0 { return }
                offset += n
            }
        }
    }

    func write(_ text: String) { write(Data(text.utf8)) }

    func close() { Darwin.close(fd) }
}

/// A Unix-socket server whose handler runs once per accepted connection.
final class TestServer: @unchecked Sendable {
    let directory: String
    let socketPath: String
    private let listenFd: Int32
    private let stopLock = NSLock()
    private var stopped = false

    init(handler: @escaping @Sendable (ServerConnection) -> Void) throws {
        directory = try makeSocketDirectory()
        socketPath = directory + "/s.sock"
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        listenFd = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listenFd, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        chmod(socketPath, 0o600)
        DispatchQueue.global().async { [self] in
            while !isStopped {
                var descriptor = pollfd(fd: listenFd, events: Int16(POLLIN), revents: 0)
                guard poll(&descriptor, 1, 100) > 0 else { continue }
                let client = accept(listenFd, nil, nil)
                guard client >= 0 else { continue }
                DispatchQueue.global().async { handler(ServerConnection(fd: client)) }
            }
            Darwin.close(listenFd)
        }
    }

    private var isStopped: Bool { stopLock.withLock { stopped } }

    func stop() {
        stopLock.withLock { stopped = true }
        try? FileManager.default.removeItem(atPath: directory)
    }
}

/// Answers every request with the matching fixture response (id rewritten to
/// the request's), mimicking a compliant daemon.
func fixtureResponder(helloFixture: String = "hello.response.json") -> @Sendable (ServerConnection) -> Void {
    { connection in
        defer { connection.close() }
        while let line = connection.readLine() {
            guard let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let method = request["method"] as? String
            else { continue }
            let name: String
            switch method {
            case "hello": name = helloFixture
            case "capabilities": name = "capabilities.response.json"
            case "status": name = "status.response.json"
            case "invoke": name = "invoke.response.json"
            case "config.get": name = "config.get.response.json"
            case "config.set": name = "config.set.response.json"
            default: name = "error.method-not-found.json"
            }
            guard var response = (try? JSONSerialization.jsonObject(with: Fixtures.data(name))) as? [String: Any]
            else { continue }
            response["id"] = request["id"]
            if let data = try? JSONSerialization.data(withJSONObject: response) { connection.write(data) }
        }
    }
}
