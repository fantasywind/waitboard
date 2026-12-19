import XCTest
@testable import LilasIPC

final class FixtureDecodingTests: XCTestCase {
    private let decoder = JSONDecoder()

    private func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try decoder.decode(T.self, from: Fixtures.data(name))
    }

    func testDecodesEveryGoldenFixture() throws {
        var covered: Set<String> = []
        func mark(_ name: String) { covered.insert(name) }

        let hello = try decode(IPCRequest<HelloParams>.self, "hello.request.json"); mark("hello.request.json")
        XCTAssertEqual(hello.params?.client?.name, "lilas-desktop")
        XCTAssertEqual(hello.params?.protocolVersion, "1.0")

        let helloResult = try decode(IPCResponse<HelloResult>.self, "hello.response.json"); mark("hello.response.json")
        XCTAssertEqual(helloResult.result, HelloResult(tool: "lilas", version: "0.1.0", protocolVersion: "1.0"))

        let caps = try decode(IPCRequest<EmptyParams>.self, "capabilities.request.json"); mark("capabilities.request.json")
        XCTAssertEqual(caps.method, "capabilities")

        let capsResult = try decode(IPCResponse<CapabilitiesResult>.self, "capabilities.response.json"); mark("capabilities.response.json")
        XCTAssertEqual(capsResult.result?.methods, IPCProtocol.Method.all)
        XCTAssertEqual(capsResult.result?.actions.map(\.risk), [.normal, .high])
        XCTAssertEqual(capsResult.result?.actions.last?.title, nil)

        _ = try decode(IPCRequest<EmptyParams>.self, "status.request.json"); mark("status.request.json")
        let status = try decode(IPCResponse<StatusResult>.self, "status.response.json"); mark("status.response.json")
        XCTAssertEqual(status.result?.health, .ok)
        XCTAssertEqual(status.result?.metrics.first?.series, [MetricPoint(ts: 1_765_800_000, value: 3)])
        XCTAssertEqual(status.result?.items.first, Item(id: "job-1", title: "nightly digest", state: "running", badges: ["loop"], actions: ["loop.pause"]))

        let subscribe = try decode(IPCRequest<SubscribeParams>.self, "subscribe.request.json"); mark("subscribe.request.json")
        XCTAssertEqual(subscribe.params, SubscribeParams(types: ["loop.job.failed"], minSeverity: .notice))
        let ack = try decode(IPCResponse<SubscribeResult>.self, "subscribe.response.json"); mark("subscribe.response.json")
        XCTAssertEqual(ack.result?.subscription, "sub-1")

        let invoke = try decode(IPCRequest<InvokeParams>.self, "invoke.request.json"); mark("invoke.request.json")
        XCTAssertEqual(invoke.params, InvokeParams(action: "loop.pause", args: ["minutes": 30]))
        let invoked = try decode(IPCResponse<InvokeResult>.self, "invoke.response.json"); mark("invoke.response.json")
        XCTAssertEqual(invoked.result, InvokeResult(ok: true, summary: "paused for 30 minutes"))

        let configGet = try decode(IPCRequest<ConfigGetParams>.self, "config.get.request.json"); mark("config.get.request.json")
        XCTAssertEqual(configGet.params?.keys, ["notifications.disabled"])
        let configValues = try decode(IPCResponse<ConfigGetResult>.self, "config.get.response.json"); mark("config.get.response.json")
        XCTAssertEqual(configValues.result?.values, ["notifications.disabled": false])

        let configSet = try decode(IPCRequest<ConfigSetParams>.self, "config.set.request.json"); mark("config.set.request.json")
        XCTAssertEqual(configSet.params?.values, ["notifications.disabled": true])
        let configSetResult = try decode(IPCResponse<ConfigSetResult>.self, "config.set.response.json"); mark("config.set.response.json")
        XCTAssertEqual(configSetResult.result, ConfigSetResult(ok: true, values: ["notifications.disabled": true]))

        let failure = try decode(IPCResponse<EmptyParams>.self, "error.method-not-found.json"); mark("error.method-not-found.json")
        XCTAssertEqual(failure.error?.code, IPCErrorCode.methodNotFound)
        XCTAssertNil(failure.result)

        let notification = try decode(EventNotification.self, "event.notification.json"); mark("event.notification.json")
        XCTAssertEqual(notification.params.event.severity, .warning)
        XCTAssertEqual(notification.params.event.actions, ["loop.retry", "approval.approve", "approval.reject"])
        let approvalArgs: [String: IPCScalar] = [
            "id": "apr-0123456789abcdef0123456789abcdef",
            "digest": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        ]
        XCTAssertEqual(
            notification.params.event.actionArgs,
            ["approval.approve": approvalArgs, "approval.reject": approvalArgs]
        )
        XCTAssertTrue(notification.params.event.hasValidBody)

        let confirmed = try decode(IPCRequest<InvokeParams>.self, "invoke-confirmed.request.json"); mark("invoke-confirmed.request.json")
        XCTAssertEqual(confirmed.params?.confirm, true)
        XCTAssertEqual(
            confirmed.params?.confirmation,
            ConfirmationProof(id: "cfm_0123456789abcdef0123456789abcdef", nonce: "n0")
        )
        let pending = try decode(IPCResponse<EmptyParams>.self, "error.confirmation-required.json"); mark("error.confirmation-required.json")
        XCTAssertEqual(pending.error?.code, IPCErrorCode.confirmationRequired)
        XCTAssertEqual(pending.error?.data?.confirmationId, "cfm_0123456789abcdef0123456789abcdef")
        let requested = try decode(EventNotification.self, "event.confirmation-requested.json"); mark("event.confirmation-requested.json")
        XCTAssertEqual(requested.params.event.type, IPCProtocol.confirmationEventType)
        XCTAssertEqual(requested.params.event.confirmation?.nonce, "n0")
        XCTAssertTrue(requested.params.event.hasValidBody)

        // A new fixture without a case above fails here, not silently.
        XCTAssertEqual(covered, Set(Fixtures.names))
        XCTAssertEqual(Fixtures.names.count, 19)
    }

    /// An event from a daemon that predates `actionArgs` decodes with none.
    func testEventWithoutActionArgsDecodesAsEmpty() throws {
        let json = #"""
        {"id":"evt-1","source":"loop","type":"approval-new","severity":"notice","title":"t","body":"b","actions":["approval.approve"],"ts":1}
        """#
        let event = try decoder.decode(Event.self, from: Data(json.utf8))
        XCTAssertEqual(event.actions, ["approval.approve"])
        XCTAssertTrue(event.actionArgs.isEmpty)
    }

    /// Args with a key outside the whitelist are dropped for that action only.
    func testEventActionArgsWithUnknownKeyAreDropped() throws {
        let json = #"""
        {"id":"evt-1","source":"loop","type":"approval-new","severity":"notice","title":"t","body":"b",
         "actions":["approval.approve","approval.reject"],
         "actionArgs":{"approval.approve":{"id":"a","digest":"d","body":"secret"},
                       "approval.reject":{"id":"a","digest":"d"}},"ts":1}
        """#
        let event = try decoder.decode(Event.self, from: Data(json.utf8))
        XCTAssertNil(event.actionArgs["approval.approve"])
        XCTAssertEqual(event.actionArgs["approval.reject"], ["id": "a", "digest": "d"])
        let unknown = #"""
        {"id":"evt-1","source":"loop","type":"approval-new","severity":"notice","title":"t","body":"b",
         "actions":["approval.approve"],"actionArgs":{"approval.approve":{"id":"a","extra":"x"}},"ts":1}
        """#
        XCTAssertTrue(try decoder.decode(Event.self, from: Data(unknown.utf8)).actionArgs.isEmpty)
    }

    func testEventActionArgsRoundTrip() throws {
        let event = Event(
            id: "e", source: "loop", type: "approval-new", severity: .notice, title: "t", body: "b",
            actions: ["work.complete"], actionArgs: ["work.complete": ["id": "task-1", "projectId": "project-1", "requestId": "req-1"]], ts: 1
        )
        let again = try decoder.decode(Event.self, from: try JSONEncoder().encode(event))
        XCTAssertEqual(again, event)
    }

    func testRequestsEncodeBackToTheirFixtures() throws {
        func assertRoundTrip<P: Codable & Sendable>(_ type: IPCRequest<P>.Type, _ name: String) throws {
            let request = try decoder.decode(type, from: Fixtures.data(name))
            let encoded = try JSONEncoder().encode(request)
            XCTAssertEqual(
                try JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                try JSONSerialization.jsonObject(with: Fixtures.data(name)) as? NSDictionary,
                name
            )
        }
        try assertRoundTrip(IPCRequest<HelloParams>.self, "hello.request.json")
        try assertRoundTrip(IPCRequest<SubscribeParams>.self, "subscribe.request.json")
        try assertRoundTrip(IPCRequest<InvokeParams>.self, "invoke.request.json")
        try assertRoundTrip(IPCRequest<InvokeParams>.self, "invoke-confirmed.request.json")
        try assertRoundTrip(IPCRequest<ConfigGetParams>.self, "config.get.request.json")
        try assertRoundTrip(IPCRequest<ConfigSetParams>.self, "config.set.request.json")
    }

    func testIgnoresUnknownFieldsAndAppliesDefaults() throws {
        let json = #"{"id":"a","title":"t","state":"s","future":{"x":1}}"#
        let item = try decoder.decode(Item.self, from: Data(json.utf8))
        XCTAssertEqual(item, Item(id: "a", title: "t", state: "s"))
    }

    func testProtocolVersionParsing() {
        XCTAssertEqual(ProtocolVersion("1.0"), ProtocolVersion(major: 1, minor: 0))
        XCTAssertNil(ProtocolVersion("1"))
        XCTAssertNil(ProtocolVersion("1.x"))
        XCTAssertNil(ProtocolVersion("1.0.0"))
    }

    func testSeverityOrderingAndDoNotDisturb() {
        XCTAssertTrue(Severity.info < .notice && Severity.notice < .warning && Severity.warning < .critical)
        XCTAssertEqual(Severity.allCases.filter(\.breaksThroughDoNotDisturb), [.critical])
    }
}
