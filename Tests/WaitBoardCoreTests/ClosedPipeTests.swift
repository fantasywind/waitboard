import Foundation
import WaitBoardHost
import XCTest
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// `waitboard ... | head` under a parent that ignores SIGPIPE: writing must fail quietly, not raise.
final class ClosedPipeTests: XCTestCase {
    func testTheCommandLineKeepsItsExitStatusWhenNobodyReadsItsOutput() {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        close(ends[0])
        let previous = signal(SIGPIPE, SIG_IGN)
        let out = dup(1), err = dup(2)
        fflush(nil)
        dup2(ends[1], 1)
        dup2(ends[1], 2)
        WaitCLI.say("a line nobody reads")
        let unknown = CLIMain.main(["nonsense"])
        let badFlag = CLIMain.main(["wait", "--bogus"])
        fflush(nil)
        dup2(out, 1)
        dup2(err, 2)
        close(out)
        close(err)
        close(ends[1])
        _ = signal(SIGPIPE, previous)
        XCTAssertEqual(unknown, 2)
        XCTAssertEqual(badFlag, 2)
    }
}
