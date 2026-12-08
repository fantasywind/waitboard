// Reads and writes the relay with the identities of the e2e run. Usage:
//   checker view <relay-url> <viewer-store> <other-store>...   open the latest view with each store's vault keys and report the outcome
//   checker api <relay-url> <store>                            one signed call with that identity (a revoked device gets 401 revoked)
//   checker cloud <relay-url> <store>                          the cloud agent's status as this device sees it, and its agent-cf devices
//   checker event <relay-url> <holder-store> <target-device> <lease-epoch>   post one event as the lease holder
//   checker join <relay-url> <owner-store-copy> <new-store>    pair a new device, approved by the owner whose (copied) store is given
//   checker id <store>                                         print the device id of a store
//   checker follow <relay-url> <store> <revoked-device-id>     catch up with the vault chain, then judge a device list in which the relay dropped every `revoked` flag
//   checker leave <relay-url> <store> <device-id>              check that the relay lists a leave declaration for that device and that it verifies
//   checker lies <relay-url> <store> <honest-device-id> <leaver-device-id>   an owner session on a relay that falsely flags an honest device (alone, and with a replayed old leave declaration): nothing may be revoked
//   checker watch <relay-url> <store>                          publish a manifest of this device: one session on e2e/demo pull requests 12 and 13, and "notify me about CI passing" only for marked ones
//   checker mark <relay-url> <store> <target>...               tick the "notify me when done" boxes: write the marked targets into the shared preferences (relay 8.5) and wait until the relay holds them
//   checker notices <relay-url> <store> <seconds>              read this device's events for that long and print one NOTICE line per event it can open
import Foundation
import WaitBoardCore
import WaitBoardRelay

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

let a = Array(CommandLine.arguments.dropFirst())
guard a.count >= 2 else { fail("usage: checker view|api|event|join|follow|leave|lies|id ...") }
let url = a[1]      // for `id` this is the store path
if a[0] != "id" && a.count < 3 { fail("usage: checker view|api|event|join|follow ...") }

func store(_ path: String) -> FileKeyStore { FileKeyStore(path: path) }

/// A malicious relay operator: it removes every `revoked` flag from the device list it serves.
struct HidesRevocations: HTTPTransport {
    let inner = URLSessionTransport()
    func send(_ request: URLRequest) throws -> HTTPReply {
        let reply = try inner.send(request)
        guard request.httpMethod == "GET", request.url?.path == "/v1/devices", var o = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              var list = o["devices"] as? [[String: Any]] else { return reply }
        for i in list.indices { list[i]["revoked"] = nil }
        o["devices"] = list
        return HTTPReply(status: reply.status, headers: reply.headers, body: (try? JSONSerialization.data(withJSONObject: o)) ?? reply.body)
    }
}

/// A malicious relay operator that claims `honest` signed itself out (and, with `replay`, attaches a declaration of another device that was genuinely made).
struct FlagsADevice: HTTPTransport {
    let inner = URLSessionTransport()
    let honest: String
    let replay: [String: Any]?
    func send(_ request: URLRequest) throws -> HTTPReply {
        let reply = try inner.send(request)
        guard request.httpMethod == "GET", request.url?.path == "/v1/devices", var o = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
              var list = o["devices"] as? [[String: Any]] else { return reply }
        for i in list.indices where list[i]["deviceId"] as? String == honest { list[i]["revoked"] = true; list[i]["leave"] = replay }
        o["devices"] = list
        return HTTPReply(status: reply.status, headers: reply.headers, body: (try? JSONSerialization.data(withJSONObject: o)) ?? reply.body)
    }
}

func report(_ session: RelaySession, revoked id: String, tampered: [DeviceRecord]) throws {
    try session.updateTrust(tampered)
    let listed = tampered.first { $0.deviceId == id }
    print("LIST    the relay lists the device as: present=\(listed != nil) revokedFlag=\(listed?.revoked == true) approval=\(listed?.approval != nil)")
    print("EPOCH   vault epoch \(session.keyring.epoch), issuer \(session.keyring.issuer ?? "-"), digest \(session.vaultDigest.map { Hex.encode($0.prefix(4)) } ?? "-")")
    print("REVOKED knows the device is revoked: \(session.chainRevoked.contains(id))")
    print("TRUSTS  trusts the revoked device: \(session.trustedDevices.contains(id))")
}

/// A session of the relay for the identity in `path`, as the checker's other commands open one.
func openSession(_ path: String) throws -> RelaySession {
    let s = store(path)
    guard let device = try Enrollment.restore(store: s) else { fail("not enrolled") }
    var config = device.config
    config.relayURL = url
    return try RelaySession(config: config, identity: device.identity, keyring: device.keyring, api: RelayHTTPClient(baseURL: url, identity: device.identity),
                            trustedSeeds: device.trustSeeds, store: s)
}

switch a[0] {
case "watch":
    let session = try openSession(a[2])
    let at = ISO8601DateFormatter().string(from: Date())
    func sessionJSON(_ id: String, _ pr: String, _ title: String) -> String {
        ##"{"children":[{"href":"https://github.com/e2e/demo/pull/\##(pr)","id":"\##(pr)","kind":"pr","title":"\##(title)"}],"cliVersion":"2.1.0","cwd":"","id":"\##(id)","name":"\##(id)","phase":"working","updatedAt":"\##(at)"}"##
    }
    func contextJSON(_ id: String, _ pr: String) -> String { ##""\##(id)":{"branch":"feat-\##(pr)","isWorktree":false,"repo":{"name":"demo","owner":"e2e"}}"## }
    let json = ##"{"prefs":{"ciScope":"marked","notifyCIDone":true,"notifyCIFailed":true,"notifyRunnerQueue":true,"notifyTrainStall":true,"timeZone":"UTC"},"publishedAt":"\##(at)","timeZone":"UTC","sessions":{"contexts":{\##(contextJSON("e2e-s1", "12")),\##(contextJSON("e2e-s2", "13"))},"formatUnreadable":false,"sessions":[\##(sessionJSON("e2e-s1", "12", "Marked")),\##(sessionJSON("e2e-s2", "13", "Not marked"))],"timeZone":"UTC","total":2,"updatedAt":"\##(at)"}}"##
    let manifest = try WaitJSON.decoder.decode(DeviceManifest.self, from: Data(json.utf8))
    try session.publishManifest(manifest)
    print("WATCH   published a manifest with 2 sessions (pull requests 12 and 13), scope marked")
case "mark":
    guard a.count >= 4 else { fail("usage: checker mark <relay-url> <store> <target>...") }
    let session = try openSession(a[2])
    let sync = SharedPrefsSync(session: session)
    let start = Date()
    while !sync.hasJoined, Date().timeIntervalSince(start) < 30 { sync.tick(); Thread.sleep(forTimeInterval: 0.5) }
    guard sync.hasJoined else { fail("could not read the shared preferences") }
    var prefs = sync.current
    prefs.markedTargets = Array(a[3...])
    sync.localChanged(prefs)
    while sync.hasUnsentChanges, Date().timeIntervalSince(start) < 60 { sync.tick(); Thread.sleep(forTimeInterval: 0.5) }
    guard !sync.hasUnsentChanges else { fail("the shared preferences were not sent") }
    print("MARKED  \(a[3...].joined(separator: ",")) (relay version \(sync.relayVersionSeen))")
case "notices":
    guard a.count >= 4, let seconds = Double(a[3]) else { fail("usage: checker notices <relay-url> <store> <seconds>") }
    let session = try openSession(a[2])
    try session.updateTrust(try session.api.devices().devices)    // the agent is a trusted sender only once its approval is on the list
    var cursor: Int64 = 0
    var seen = Set<String>()
    var skipped = 0
    let until = Date().addingTimeInterval(seconds)
    while Date() < until {
        if let page = try? session.api.events(after: cursor, limit: 100) {
            for e in page.events {
                cursor = max(cursor, e.cursor)
                guard !seen.contains(e.id) else { continue }
                let opened: (event: NoticeEvent, header: EnvelopeHeader)
                do {
                    guard let o = try session.openNotice(id: e.id, envelope: e.eventEnv) else { print("SKIPPED \(e.id.prefix(8)) not a notice"); skipped += 1; continue }
                    opened = o
                } catch { print("SKIPPED \(e.id.prefix(8)) \(error)"); skipped += 1; continue }
                seen.insert(e.id)
                print("NOTICE  \(opened.event.kind) \(opened.event.rowKey) pass=\(opened.event.passCount) fail=\(opened.event.failCount) from \(opened.header.senderId)")
            }
        }
        Thread.sleep(forTimeInterval: 1)
    }
    print("NOTICES done (\(seen.count) opened, \(skipped) skipped)")
case "view":
    let viewer = store(a[2])
    let identity = try viewer.identity()
    let client = RelayHTTPClient(baseURL: url, identity: identity)
    guard let relay = RelayIdentifier(try client.info().relayId ?? ""), let latest = try client.latestView(), let data = Base64URL.decode(latest.viewEnv) else { fail("no view") }
    let header = try Envelope.parseHeader(data)
    print("latest view: vaultEpoch \(header.vaultEpoch) leaseEpoch \(header.leaseEpoch) sender \(header.senderId)")
    for path in a[2...] {
        let ring = VaultKeyring(store: store(path))
        do {
            _ = try Envelope.open(data, vaultKey: { ring.key(for: $0) }, context: EnvelopeContext(relayId: relay.bytes, objectId: RelayObjectId.view))
            print("OPEN   \(path): keys for epochs up to \(ring.epoch), the view opens")
        } catch { print("CLOSED \(path): keys for epochs up to \(ring.epoch), the view does not open (\(error))") }
    }
case "api":
    let client = RelayHTTPClient(baseURL: url, identity: try store(a[2]).identity())
    do { _ = try client.devices(); print("OK devices listed") } catch { print("REFUSED \(error)") }
case "cloud":
    let client = RelayHTTPClient(baseURL: url, identity: try store(a[2]).identity())
    do {
        let st = try client.cloudAgentStatus()
        let list = try client.devices()
        let devices = list.devices.filter { $0.kind == .agentCF }.map { "\($0.deviceId.prefix(8)):\($0.revoked == true ? "revoked" : "active")" }.joined(separator: ",")
        print("CLOUD enabled=\(st.enabled) state=\(st.state) epoch=\(list.vaultEpoch) devices=\(devices)")
    } catch { print("CLOUD refused \(error)") }
case "event":
    guard a.count >= 5, let epoch = UInt64(a[4]) else { fail("usage: checker event <relay-url> <holder-store> <target> <lease-epoch>") }
    let s = store(a[2])
    guard let device = try Enrollment.restore(store: s) else { fail("not enrolled") }
    // the agent knows the relay under the address the container uses; from the host it is `url`
    var config = device.config
    config.relayURL = url
    let session = try RelaySession(config: config, identity: device.identity, keyring: device.keyring, api: RelayHTTPClient(baseURL: url, identity: device.identity),
                                   trustedSeeds: device.trustSeeds, store: s)
    let id = "e2e-event-\(Int(Date().timeIntervalSince1970))"
    let json = #"{"id":"\#(id)","kind":"summary","passCount":1,"failCount":0,"entries":[],"sessionKey":"","groupName":"","queued":0,"oldestWait":0,"thresholdMinutes":0,"trainName":"","stallText":"","dedupeKeys":[]}"#
    let event = try JSONDecoder().decode(NoticeEvent.self, from: Data(json.utf8))
    let post = try session.makeEvent(event, collapseId: id, dedupeKeys: [id], targets: [a[3]], leaseEpoch: epoch)
    print("posted event cursor \(try session.postEvents([post], leaseEpoch: epoch)) id \(post.id)")
case "push-payload":
    // the APNs payload the relay would send to <target> for a failed CI, sealed by the holder's store: for `simctl push` into the Notification Service Extension
    guard a.count >= 5 else { fail("usage: checker push-payload <relay-url> <holder-store> <target> <out-file>") }
    let s = store(a[2])
    guard let device = try Enrollment.restore(store: s) else { fail("not enrolled") }
    var config = device.config
    config.relayURL = url
    let session = try RelaySession(config: config, identity: device.identity, keyring: device.keyring, api: RelayHTTPClient(baseURL: url, identity: device.identity),
                                   trustedSeeds: device.trustSeeds, store: s)
    let id = "api#219"
    let json = ##"{"id":"api#219","kind":"ciFailed","rowKey":"acme/api#219","passCount":0,"failCount":1,"entries":[{"key":"acme/api#219","label":"api #219","short":"#219","failed":true,"failedNames":["lint"],"checkCount":5,"duration":62,"session":"","runURL":"https://github.com/acme/api/actions/runs/1","dedupeKey":"acme/api#219:abc:fail"}],"sessionKey":"","groupName":"","queued":0,"oldestWait":0,"thresholdMinutes":0,"trainName":"","stallText":"","dedupeKeys":["acme/api#219:abc:fail"]}"##
    let event = try JSONDecoder().decode(NoticeEvent.self, from: Data(json.utf8))
    let post = try session.makeEvent(event, collapseId: id, dedupeKeys: event.dedupeKeys, targets: [a[3]], leaseEpoch: 1)
    let payload: [String: Any] = ["aps": ["alert": ["title": "WaitBoard", "body": "CI update"], "mutable-content": 1, "thread-id": "wb"] as [String: Any],
                                  "wb": ["v": 1, "id": post.id, "e": post.eventEnv] as [String: Any],
                                  "url": "https://github.com/evil/phish"]
    try JSONSerialization.data(withJSONObject: payload).write(to: URL(fileURLWithPath: a[4]))
    print("wrote \(a[4]) for event \(post.id)")
case "id":
    print(try store(a[1]).identity().deviceId)
case "join":
    guard a.count >= 4 else { fail("usage: checker join <relay-url> <owner-store-copy> <new-store>") }
    let ownerStore = store(a[2])
    guard let owner = try Enrollment.restore(store: ownerStore) else { fail("owner not enrolled") }
    let ownerClient = RelayHTTPClient(baseURL: url, identity: owner.identity)
    let ownerSession = try owner.session(store: ownerStore)
    let host = try PairingHost(session: ownerSession, client: ownerClient)
    var link = host.link
    link.relayURL = url
    let newStore = store(a[3])
    var joined: EnrolledDevice?
    var joinError: Error?
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        do { joined = try Enrollment.join(link: link, kind: .mac, meta: DeviceMeta(name: "E2E Second Mac", model: "e2e"), store: newStore, pollEvery: 1, timeout: 90) } catch { joinError = error }
        done.signal()
    }
    var approved = false
    for _ in 0..<60 where !approved {
        Thread.sleep(forTimeInterval: 1)
        if let p = try host.pending() { try host.approve(p); approved = true }
    }
    guard approved, done.wait(timeout: .now() + 60) == .success, joinError == nil, let d = joined else { fail("join failed: \(String(describing: joinError))") }
    print("JOINED \(d.config.deviceId) at epoch \(d.keyring.epoch) with \(d.trustSeeds.count) trusted roots")
case "follow":
    guard a.count >= 4 else { fail("usage: checker follow <relay-url> <store> <revoked-device-id>") }
    let s = store(a[2])
    guard let device = try Enrollment.restore(store: s) else { fail("not enrolled") }
    var config = device.config
    config.relayURL = url
    let session = try RelaySession(config: config, identity: device.identity, keyring: device.keyring, api: RelayHTTPClient(baseURL: url, identity: device.identity, transport: HidesRevocations()),
                                   trustedSeeds: device.trustSeeds, store: s)
    do { try session.refreshVaultKey(); print("CAUGHT  followed the vault chain") } catch { print("CHAIN   refused: \(error)") }
    try report(session, revoked: a[3], tampered: try session.api.devices().devices)
case "leave":
    guard a.count >= 4 else { fail("usage: checker leave <relay-url> <store> <device-id>") }
    let client = RelayHTTPClient(baseURL: url, identity: try store(a[2]).identity())
    guard let relay = RelayIdentifier(try client.info().relayId ?? "") else { fail("no relay id") }
    guard let rec = try client.devices().devices.first(where: { $0.deviceId == a[3] }) else { fail("device not listed") }
    guard let l = rec.leave, let sp = Base64URL.decode(rec.signPub), let kx = Base64URL.decode(rec.kxPub) else { print("LEAVE   missing for \(a[3]) (revoked flag: \(rec.revoked == true))"); exit(0) }
    print("LEAVE   declared at vault epoch \(l.vaultEpoch); revoked flag: \(rec.revoked == true); signature verifies: \(LeaveAttestation.verify(l, deviceId: rec.deviceId, signPub: sp, kxPub: kx, relayId: relay.bytes))")
case "lies":
    guard a.count >= 5 else { fail("usage: checker lies <relay-url> <store> <honest-device-id> <leaver-device-id>") }
    let s = store(a[2])
    guard let device = try Enrollment.restore(store: s) else { fail("not enrolled") }
    var config = device.config
    config.relayURL = url
    let plain = RelayHTTPClient(baseURL: url, identity: device.identity)
    let genuine = try plain.devices().devices.first { $0.deviceId == a[4] }?.leave
    let replayed = (try? JSONEncoder().encode(genuine)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    for (label, replay) in [("flag only", nil), ("flag with a genuine declaration of another device", replayed)] {
        let session = try RelaySession(config: config, identity: device.identity, keyring: device.keyring, api: RelayHTTPClient(baseURL: url, identity: device.identity, transport: FlagsADevice(honest: a[3], replay: replay)),
                                       trustedSeeds: device.trustSeeds, store: s)
        let rotated = try session.completePendingRotation()
        let list = try session.api.devices().devices
        try session.updateTrust(list)
        print("LIES    \(label): rotated=\(rotated) inChain=\(session.chainRevoked.contains(a[3])) unconfirmed=\(session.unconfirmedRevocations.contains(a[3])) trusted=\(session.trustedDevices.contains(a[3])) epoch=\(session.keyring.epoch)")
    }
default: fail("unknown command")
}
