import XCTest
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif
@testable import WaitBoardCore

private func sysBind(_ fd: Int32, _ a: UnsafePointer<sockaddr>, _ l: socklen_t) -> Int32 {
    #if canImport(Darwin)
    return Darwin.bind(fd, a, l)
    #elseif canImport(Glibc)
    return Glibc.bind(fd, a, l)
    #else
    return Musl.bind(fd, a, l)
    #endif
}

/// P14: the real transport (URLSession, libcurl on Linux) must hand a 304 to the client untouched so the cached body is used and the answer is counted as free.
final class URLSessionTransportTests: XCTestCase {
    /// A one-thread HTTP server on 127.0.0.1: the first GET answers 200 with an ETag, a GET with a matching If-None-Match answers 304.
    private final class Server {
        let port: UInt16
        private let fd: Int32
        private(set) var requests: [String] = []
        private let lock = NSLock()

        init() {
            #if canImport(Glibc) || canImport(Musl)
            let stream = Int32(SOCK_STREAM.rawValue)
            #else
            let stream = SOCK_STREAM
            #endif
            let sock = socket(AF_INET, stream, 0)
            var yes: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            addr.sin_port = 0
            _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sysBind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            listen(sock, 8)
            var bound = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
            fd = sock
            port = UInt16(bigEndian: bound.sin_port)
            Thread.detachNewThread { [self] in serve() }
        }

        private func serve() {
            while true {
                let c = accept(fd, nil, nil)
                if c < 0 { return }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = read(c, &buf, buf.count)
                let text = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                lock.lock(); requests.append(text); lock.unlock()
                let conditional = text.lowercased().contains("if-none-match: \"v1\"")
                let body = #"{"hello":"world"}"#
                let head = conditional
                    ? "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\nConnection: close\r\n\r\n"
                    : "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nETag: \"v1\"\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                let out = Array(head.utf8)
                _ = write(c, out, out.count)
                close(c)
            }
        }

        func stop() { close(fd) }
    }

    func testA304IsPassedThroughAndTheCachedBodyIsReturnedAndCountedAsCached() throws {
        let server = Server()
        defer { server.stop() }
        let usage = UsageMeter()
        let client = GitHubClient(transport: URLSessionTransport(), tokenSource: { "t" }, usage: usage, baseURL: "http://127.0.0.1:\(server.port)")
        let first = try client.rest("repos/o/r/thing", category: .discovery)
        XCTAssertFalse(first.notModified)
        let second = try client.rest("repos/o/r/thing", category: .discovery)
        XCTAssertTrue(second.notModified, "the 304 reached the client (no URL cache swapped it for a 200)")
        XCTAssertEqual((second.json as? [String: Any])?["hello"] as? String, "world")
        XCTAssertEqual(usage.hourly().restCalls, 1, "only the 200 is charged")
        XCTAssertTrue(server.requests.last?.lowercased().contains("if-none-match") ?? false)
    }
}
