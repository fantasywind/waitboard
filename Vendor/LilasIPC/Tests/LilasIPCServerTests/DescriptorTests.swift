import Darwin
import Foundation
import LilasIPC
import XCTest
@testable import LilasIPCServer

final class DescriptorTests: XCTestCase {
    func testServerDescriptorsAreCloseOnExec() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertNotNil(client.call(1, "hello")?["result"])
        XCTAssertGreaterThanOrEqual(fixture.server.listeningDescriptor, 0)
        XCTAssertTrue(FileDescriptors.hasCloseOnExec(fixture.server.listeningDescriptor))
        let accepted = fixture.server.connectionDescriptors
        XCTAssertEqual(accepted.count, 1)
        XCTAssertTrue(accepted.allSatisfy(FileDescriptors.hasCloseOnExec))
    }

    /// A client that ran out of time is gone before the server takes its connection; answering it must not end the process.
    func testClientsThatHangUpBeforeTheyAreAcceptedDoNoHarm() throws {
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        for _ in 0..<300 {
            let gone = try fixture.client()
            gone.send(Frames.request(1, "hello"))
        }
        // The last of them may still hold their places.
        let answered = try (0..<20).contains { _ in
            if try fixture.client().call(2, "hello")?["result"] != nil { return true }
            usleep(100_000)
            return false
        }
        XCTAssertTrue(answered)
    }

    /// Spawns a child with plain `posix_spawn` (everything not close-on-exec
    /// is inherited) and has it list the descriptors it holds.
    private func descriptorsHeldByChild() throws -> Set<Int32> {
        let script = #"use POSIX; for my $i (3..255) { my $d = POSIX::dup($i); if (defined $d) { print "$i\n"; POSIX::close($d) } }"#
        var output: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&output), 0)
        FileDescriptors.setCloseOnExec(output[0])
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, output[1], 1)
        let arguments = ["perl", "-e", script]
        let cArguments: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { cArguments.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/usr/bin/perl", &actions, nil, cArguments, environ)
        close(output[1])
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
        let data = FileHandle(fileDescriptor: output[0], closeOnDealloc: true).readDataToEndOfFile()
        var exit: Int32 = 0
        waitpid(pid, &exit, 0)
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { Int32($0) })
    }

    func testChildDoesNotInheritServerDescriptors() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/usr/bin/perl"))
        let fixture = try ServerFixture()
        defer { fixture.stop() }
        let client = try fixture.client()
        XCTAssertNotNil(client.call(1, "hello")?["result"])
        let held = try descriptorsHeldByChild()
        XCTAssertFalse(held.contains(fixture.server.listeningDescriptor), "the listen descriptor must not leak")
        for connection in fixture.server.connectionDescriptors {
            XCTAssertFalse(held.contains(connection), "an accepted connection must not leak")
        }
    }
}
