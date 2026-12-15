import Darwin
import Foundation
import LilasIPC
import XCTest
@testable import LilasIPCServer

final class PeerPolicyTests: XCTestCase {
    func testRequirementsNeedATeamOrTheAdHocSwitch() {
        XCTAssertEqual(PeerPolicy(identifiers: ["com.lilas.a"]).requirements, [])
        XCTAssertEqual(PeerPolicy(identifiers: [], allowAdHoc: true).requirements, [])
        XCTAssertEqual(PeerPolicy(identifiers: ["com.lilas.a"], allowAdHoc: true).requirements, [#"identifier "com.lilas.a""#])
        XCTAssertEqual(
            PeerPolicy(identifiers: ["com.lilas.a"], teamId: "ABCDE12345").requirements,
            [#"anchor apple generic and identifier "com.lilas.a" and certificate leaf[subject.OU] = "ABCDE12345""#]
        )
    }

    func testTeamIdTakesPrecedenceOverTheAdHocSwitch() {
        let policy = PeerPolicy(identifiers: ["com.lilas.a"], teamId: "ABCDE12345", allowAdHoc: true)
        XCTAssertTrue(policy.requirements.allSatisfy { $0.hasPrefix("anchor apple generic") })
        XCTAssertTrue(policy.requireHardenedRuntime)
        XCTAssertFalse(PeerPolicy(identifiers: ["x"], allowAdHoc: true).requireHardenedRuntime)
    }

    func testIdentifiersThatCouldBreakTheRequirementAreRefused() {
        for bad in [#"a" or anchor apple or identifier "b"#, "a b", "", "a\"", "a;b"] {
            XCTAssertEqual(PeerPolicy(identifiers: [bad], allowAdHoc: true).requirements, [], bad)
        }
        XCTAssertEqual(PeerPolicy(identifiers: ["ok"], teamId: #"X" or "1"="1"#).requirements, [])
    }

    func testVerifierRejectsMissingAndForgedEvidence() {
        let verifier = SecCodePeerVerifier(policy: PeerPolicy(identifiers: ["com.lilas.a"], allowAdHoc: true))
        XCTAssertEqual(verifier.verify(nil), .rejected("no peer evidence"))
        // A made-up audit token names no live process.
        let forged = PeerEvidence(auditToken: Data(repeating: 7, count: MemoryLayout<audit_token_t>.size))
        guard case .rejected = verifier.verify(forged) else { return XCTFail("a forged token must be rejected") }
        guard case .rejected = verifier.verify(PeerEvidence(auditToken: Data([1, 2, 3]))) else {
            return XCTFail("a short token must be rejected")
        }
        // A policy that accepts nobody rejects before looking at the process.
        let empty = SecCodePeerVerifier(policy: PeerPolicy(identifiers: ["com.lilas.a"]))
        XCTAssertEqual(empty.verify(forged), .rejected("policy accepts nobody"))
    }

    func testEvidenceReadFromASocketNamesTheOtherEnd() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { fds.forEach { close($0) } }
        let evidence = try XCTUnwrap(PeerEvidence.read(fd: fds[0]))
        XCTAssertEqual(evidence.pid, getpid())
        XCTAssertEqual(evidence.auditToken.count, MemoryLayout<audit_token_t>.size)
    }

    func testRunningTestProcessDoesNotSatisfyAnUnrelatedPolicy() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { fds.forEach { close($0) } }
        let evidence = try XCTUnwrap(PeerEvidence.read(fd: fds[0]))
        let wrongIdentifier = SecCodePeerVerifier(policy: PeerPolicy(identifiers: ["com.lilas.not-this"], allowAdHoc: true))
        guard case .rejected = wrongIdentifier.verify(evidence) else { return XCTFail("wrong identifier must be rejected") }
        let wrongTeam = SecCodePeerVerifier(policy: PeerPolicy(identifiers: ["com.lilas.not-this"], teamId: "ABCDE12345"))
        guard case .rejected = wrongTeam.verify(evidence) else { return XCTFail("wrong team must be rejected") }
    }
}

/// Real code-signature checks: small C clients signed ad-hoc with chosen
/// identifiers connect to a server that uses the real `SecCodePeerVerifier`.
/// Needs `cc` and `codesign`; skipped when either is missing. Never touches
/// the Keychain (ad-hoc signing uses no identity).
final class RealSignatureTests: XCTestCase {
    private var work = ""
    private let goodIdentifier = "com.lilas.test.good"

    override func setUpWithError() throws {
        for tool in ["/usr/bin/cc", "/usr/bin/codesign", "/usr/bin/perl"] where !FileManager.default.isExecutableFile(atPath: tool) {
            throw XCTSkip("\(tool) is not available")
        }
        work = try makeSocketDirectory()
        try Self.clientSource.write(toFile: work + "/client.c", atomically: true, encoding: .utf8)
        try run("/usr/bin/cc", ["-o", work + "/base", work + "/client.c"])
    }

    override func tearDown() {
        if !work.isEmpty { try? FileManager.default.removeItem(atPath: work) }
    }

    private static let clientSource = #"""
    #include <stdio.h>
    #include <string.h>
    #include <sys/socket.h>
    #include <sys/un.h>
    #include <unistd.h>
    int main(int c, char **v) {
      int fd = socket(AF_UNIX, SOCK_STREAM, 0);
      struct sockaddr_un a; memset(&a, 0, sizeof a);
      a.sun_family = AF_UNIX; strncpy(a.sun_path, v[1], sizeof(a.sun_path) - 1);
      if (connect(fd, (struct sockaddr *)&a, sizeof a)) return 2;
      dprintf(fd, "%s\n", v[2]);
      char b[4096]; size_t n = 0; ssize_t r;
      while (n < sizeof b - 1 && (r = read(fd, b + n, sizeof b - 1 - n)) > 0) { n += r; if (memchr(b, '\n', n)) break; }
      b[n] = 0; fputs(b, stdout); return 0;
    }
    """#

    @discardableResult
    private func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    private func makeClient(named name: String, identifier: String) throws -> String {
        let path = work + "/" + name
        try FileManager.default.copyItem(atPath: work + "/base", toPath: path)
        try run("/usr/bin/codesign", ["-f", "-s", "-", "-i", identifier, path])
        return path
    }

    private func invoke(with client: String, on fixture: ServerFixture) throws -> [String: Any]? {
        let request = Frames.request(1, "invoke", ["action": "loop.pause"])
        let reply = try run(client, [fixture.socketPath, request])
        return (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any]
    }

    private func makeFixture(policy: PeerPolicy) throws -> ServerFixture {
        try ServerFixture(
            authorizer: DefaultAuthorizer(pairing: PairingAuthorizer(store: FilePairingStore(path: "/nonexistent"))),
            verifier: SecCodePeerVerifier(policy: policy)
        )
    }

    func testCorrectlySignedCallerPasses() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let client = try makeClient(named: "good", identifier: goodIdentifier)
        let reply = try invoke(with: client, on: fixture)
        XCTAssertEqual((reply?["result"] as? [String: Any])?["ok"] as? Bool, true, "\(String(describing: reply))")
        XCTAssertEqual(fixture.ran.current, ["loop.pause"])
        XCTAssertEqual(fixture.waitForAudit(1).first?.peer, goodIdentifier)
    }

    func testWrongIdentifierIsRejected() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let client = try makeClient(named: "evil", identifier: "com.lilas.test.evil")
        XCTAssertEqual(errorCode(try invoke(with: client, on: fixture)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, [])
    }

    func testBinaryModifiedAfterSigningIsRejected() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let client = try makeClient(named: "tampered", identifier: goodIdentifier)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: client))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("appended after signing".utf8))
        try handle.close()
        XCTAssertEqual(errorCode(try invoke(with: client, on: fixture)), IPCErrorCode.unauthorized)
        XCTAssertEqual(fixture.ran.current, [])
    }

    /// Never run through `codesign`: the compiler's own ad-hoc linker
    /// signature is all it has (arm64 refuses to run a binary with no
    /// signature at all, so this is the least signed caller that can connect).
    func testUnsignedClientGetsReadLevelOnly() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let client = work + "/base"
        XCTAssertEqual(errorCode(try invoke(with: client, on: fixture)), IPCErrorCode.unauthorized)
        XCTAssertEqual(errorCode(try run(client, [fixture.socketPath, Frames.request(2, "config.set", ["values": ["a": 1]])]).json), IPCErrorCode.unauthorized)
        let read = try run(client, [fixture.socketPath, Frames.request(3, "status")]).json
        XCTAssertEqual((read?["result"] as? [String: Any])?["health"] as? String, "ok")
        XCTAssertEqual(fixture.ran.current, [])
    }

    func testAnotherVendorsSignedProgramIsRejected() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let script = """
        use Socket; socket(S, PF_UNIX, SOCK_STREAM, 0); connect(S, sockaddr_un($ARGV[0])) or exit 2;
        select((select(S), $|=1)[0]); print S $ARGV[1], "\\n"; my $l = <S>; print $l;
        """
        let request = Frames.request(1, "invoke", ["action": "loop.pause"])
        let reply = try run("/usr/bin/perl", ["-e", script, fixture.socketPath, request])
        let json = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any]
        XCTAssertEqual(errorCode(json), IPCErrorCode.unauthorized, reply)
    }

    func testAdHocCallerFailsWhenATeamIdIsRequired() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], teamId: "ABCDE12345"))
        defer { fixture.stop() }
        let client = try makeClient(named: "good", identifier: goodIdentifier)
        XCTAssertEqual(errorCode(try invoke(with: client, on: fixture)), IPCErrorCode.unauthorized)
    }

    func testAdHocCallerFailsWhenNoPolicyAllowsIt() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier]))
        defer { fixture.stop() }
        let client = try makeClient(named: "good", identifier: goodIdentifier)
        XCTAssertEqual(errorCode(try invoke(with: client, on: fixture)), IPCErrorCode.unauthorized)
    }

    func testReadLevelStillWorksForARejectedCaller() throws {
        let fixture = try makeFixture(policy: PeerPolicy(identifiers: [goodIdentifier], allowAdHoc: true))
        defer { fixture.stop() }
        let client = try makeClient(named: "evil", identifier: "com.lilas.test.evil")
        let reply = try run(client, [fixture.socketPath, Frames.request(1, "status")])
        let json = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any]
        XCTAssertEqual((json?["result"] as? [String: Any])?["health"] as? String, "ok")
    }
}

private extension String {
    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(utf8))) as? [String: Any] }
}
