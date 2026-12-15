import Foundation
import LilasIPCServer

/// Command line of `lilas-ipc-gate`. The signing key is not here: the daemon
/// hands it over a pipe the gate inherits (descriptor 3), never in arguments
/// or the environment, where another process of the same user could read it.
struct GateConfig: Equatable {
    var listenPath: String
    var upstreamPath: String
    var policy: PeerPolicy
    var maxConnections: Int = 64

    enum ParseError: Error, Equatable {
        case missing(String)
        case unknown(String)
    }

    static func parse(_ arguments: [String]) throws -> GateConfig {
        var listen: String?
        var upstream: String?
        var identifiers: Set<String> = []
        var teamId: String?
        var adHoc = false
        var index = 0
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw ParseError.missing(flag) }
            return arguments[index]
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--listen": listen = try value(flag)
            case "--upstream": upstream = try value(flag)
            case "--identifiers":
                identifiers = Set(try value(flag).split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            case "--team-id": teamId = try value(flag)
            case "--allow-adhoc": adHoc = true
            default: throw ParseError.unknown(flag)
            }
            index += 1
        }
        guard let listen else { throw ParseError.missing("--listen") }
        guard let upstream else { throw ParseError.missing("--upstream") }
        return GateConfig(
            listenPath: listen,
            upstreamPath: upstream,
            policy: PeerPolicy(identifiers: identifiers, teamId: teamId, allowAdHoc: adHoc)
        )
    }
}
