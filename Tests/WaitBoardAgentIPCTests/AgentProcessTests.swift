#if os(macOS)
import Darwin
import Foundation
import LilasIPC
import XCTest

/// The built `waitboard-agent` as its own process: a peer that hangs up must never end it. It gets a throw-away
/// data directory (`WB_DATA_DIR` also isolates Keychain items and defaults), no token and no server to poll.
final class AgentProcessTests: XCTestCase {
    private var directory = ""
    private var processes: [Process] = []

    override func setUpWithError() throws {
        // a short path: the socket paths must fit in sun_path
        directory = NSTemporaryDirectory() + "wbp" + String(UUID().uuidString.prefix(6))
        try FileManager.default.createDirectory(atPath: directory + "/home", withIntermediateDirectories: true)
    }

    override func tearDown() {
        for process in processes where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(atPath: directory)
    }

    private var ipcSocket: String { directory + "/agent/waitboard-agent.sock" }
    private var controlSocket: String { directory + "/agent/relay-control.sock" }

    private func launch(_ arguments: [String], error: Any = FileHandle.nullDevice) throws -> Process {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("waitboard-agent")
        process.arguments = arguments
        process.environment = ["HOME": directory + "/home", "WB_DATA_DIR": directory, "PATH": "/usr/bin:/bin"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = error
        try process.run()
        processes.append(process)
        return process
    }

    /// Connects, sends one line and hangs up without reading the answer.
    private func hangUp(_ path: String, _ line: String) {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var quiet: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return }
        let request = Array((line + "\n").utf8)
        _ = request.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, request.count) }
    }

    private func answers(timeout: TimeInterval = 20) async -> Bool {
        let client = IPCClient(socketPath: ipcSocket, clientName: "wb-test", timeoutMs: 3000)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? await client.status()) != nil, FileManager.default.fileExists(atPath: controlSocket) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    private func assertSurvives(_ process: Process, after flood: () -> Void) async throws {
        flood()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(process.isRunning, "the agent ended (signal \(process.isRunning ? 0 : process.terminationStatus))")
        let up = await answers(timeout: 10)
        XCTAssertTrue(up)
    }

    func testTheAgentSurvivesIPCClientsThatHangUp() async throws {
        let process = try launch(["run", "--mac-host", "--no-relay", "--github-api", "http://127.0.0.1:1"])
        let up = await answers()
        XCTAssertTrue(up, "the agent did not come up")
        try await assertSurvives(process) {
            for _ in 0..<5 {
                DispatchQueue.concurrentPerform(iterations: 400) { _ in hangUp(ipcSocket, #"{"jsonrpc":"2.0","id":1,"method":"status"}"#) }
            }
        }
    }

    func testTheAgentSurvivesControlClientsThatHangUpAndASigpipe() async throws {
        let process = try launch(["run", "--mac-host", "--no-relay", "--github-api", "http://127.0.0.1:1"])
        let up = await answers()
        XCTAssertTrue(up, "the agent did not come up")
        try await assertSurvives(process) {
            DispatchQueue.concurrentPerform(iterations: 600) { _ in hangUp(controlSocket, #"{"op":"hello"}"#) }
            kill(process.processIdentifier, SIGPIPE)
        }
    }

    func testAClosedLogPipeDoesNotEndTheAgentWithASignal() throws {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        close(ends[0])
        // Not paired and no link: it has one line to say and then exits with its own code.
        let process = try launch(["run"], error: FileHandle(fileDescriptor: ends[1], closeOnDealloc: true))
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .exit)
        XCTAssertEqual(process.terminationStatus, 2)
    }
}
#endif
