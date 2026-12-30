import Foundation
import XCTest

@testable import MacParakeetCore

private struct RecordedTelemetryPayload: Decodable {
    let events: [RecordedTelemetryEvent]
}

private struct RecordedTelemetryEvent: Decodable {
    let event: String
    let session: String
    let eventId: String

    enum CodingKeys: String, CodingKey {
        case event, session
        case eventId = "event_id"
    }
}

private final class TelemetryConsent: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var readObserver: (() -> Void)?

    func isEnabled() -> Bool {
        lock.lock()
        let value = enabled
        let observer = readObserver
        lock.unlock()
        observer?()
        return value
    }

    func setEnabled(_ value: Bool) {
        lock.lock()
        enabled = value
        lock.unlock()
    }

    func observeReads(_ observer: (() -> Void)?) {
        lock.lock()
        readObserver = observer
        lock.unlock()
    }
}

private final class HeldTelemetryRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var request: TelemetryMockURLProtocol?

    func hold(_ request: TelemetryMockURLProtocol) {
        lock.lock()
        self.request = request
        lock.unlock()
    }

    func respond() {
        lock.lock()
        let request = self.request
        self.request = nil
        lock.unlock()
        request?.respond(statusCode: 200)
    }
}

private final class TelemetryMockURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var statusCode = 200
    static var payloads: [RecordedTelemetryPayload] = []
    static var requestHandler: ((TelemetryMockURLProtocol) -> Void)?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body: Data?
        if let httpBody = request.httpBody {
            body = httpBody
        } else if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var collected = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count > 0 {
                    collected.append(buffer, count: count)
                } else {
                    break
                }
            }
            stream.close()
            body = collected
        } else {
            body = nil
        }

        guard let body else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let payload = try JSONDecoder().decode(RecordedTelemetryPayload.self, from: body)
            Self.lock.lock()
            Self.payloads.append(payload)
            let handler = Self.requestHandler
            let statusCode = Self.statusCode
            Self.lock.unlock()

            if let handler {
                handler(self)
            } else {
                respond(statusCode: statusCode)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    func respond(statusCode: Int, headers: [String: String]? = nil) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    static func setRequestHandler(_ handler: ((TelemetryMockURLProtocol) -> Void)?) {
        lock.lock()
        requestHandler = handler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        payloads = []
        statusCode = 200
        requestHandler = nil
        lock.unlock()
    }

    static func recordedPayloads() -> [RecordedTelemetryPayload] {
        lock.lock()
        defer { lock.unlock() }
        return payloads
    }
}

final class TelemetryServiceTests: XCTestCase {
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TelemetryMockURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeService(
        session: URLSession? = nil,
        isEnabled: @escaping () -> Bool = { true }
    ) -> TelemetryService {
        TelemetryService(
            baseURL: URL(string: "https://localhost:9999")!,
            session: session ?? makeSession(),
            isEnabled: isEnabled
        )
    }

    override func setUp() {
        TelemetryMockURLProtocol.reset()
        Telemetry.configure(NoOpTelemetryService())
    }

    override func tearDown() {
        TelemetryMockURLProtocol.setRequestHandler(nil)
        Telemetry.configure(NoOpTelemetryService())
    }

    // MARK: - Event Queuing

    func testSendQueuesEvent() {
        let service = makeService()
        service.send(.appLaunched)
        XCTAssertEqual(service.pendingEventCount, 1)
    }

    func testSendMultipleEventsQueuesAll() {
        let service = makeService()
        service.send(.appLaunched)
        service.send(.dictationStarted(trigger: .hotkey, mode: .persistent))
        service.send(.dictationCompleted(durationSeconds: 5.0, wordCount: 42, mode: .persistent))
        XCTAssertEqual(service.pendingEventCount, 3)
    }

    // MARK: - Opt-Out

    func testSendIsNoOpWhenDisabled() {
        let service = makeService(isEnabled: { false })
        service.send(.appLaunched)
        service.send(.dictationStarted(trigger: .hotkey, mode: .hold))
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testOptOutEventBypassesDisabledCheck() {
        let service = makeService(isEnabled: { false })
        service.send(.telemetryOptedOut)
        service.send(.appLaunched)
        XCTAssertLessThanOrEqual(service.pendingEventCount, 1)
    }

    func testClearQueueDropsQueuedEventsBeforeOptOut() async throws {
        let service = makeService()
        service.send(.appLaunched)
        service.send(.dictationStarted(trigger: .hotkey, mode: .hold))
        XCTAssertEqual(service.pendingEventCount, 2)

        service.clearQueue()
        let delivered = await service.sendAndFlush(.telemetryOptedOut)

        XCTAssertTrue(delivered)
        XCTAssertEqual(service.pendingEventCount, 0)
        let events = try await eventuallyRecordedEvents()
        XCTAssertEqual(events.map(\.event), [TelemetryEventName.telemetryOptedOut.rawValue])
    }

    func testDisabledConsentDropsEventsQueuedBeforeFlush() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        service.send(.appLaunched)
        consent.setEnabled(false)

        await service.flush()

        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertTrue(TelemetryMockURLProtocol.recordedPayloads().isEmpty)
    }

    func testClearQueueAfterEncodingPreventsRequestAdmission() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        service.beforeRequestAdmission = { [weak service] in
            consent.setEnabled(false)
            service?.clearQueue()
            consent.setEnabled(true)
        }

        let handled = await service.sendAndFlush(.appLaunched)

        XCTAssertTrue(handled)
        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertTrue(TelemetryMockURLProtocol.recordedPayloads().isEmpty)
    }

    func testDisabledConsentAfterEncodingPreventsRequestAdmission() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        service.beforeRequestAdmission = { consent.setEnabled(false) }

        let handled = await service.sendAndFlush(.appLaunched)

        XCTAssertTrue(handled)
        XCTAssertTrue(TelemetryMockURLProtocol.recordedPayloads().isEmpty)
    }

    func testCancellationCompletesAnAdmittedRequest() async {
        let service = makeService()
        let started = expectation(description: "Request admitted before cancellation")
        TelemetryMockURLProtocol.setRequestHandler { _ in started.fulfill() }
        let flush = Task { await service.sendAndFlush(.appLaunched) }
        await fulfillment(of: [started], timeout: 2)

        flush.cancel()
        let handled = await flush.value

        XCTAssertFalse(handled)
        XCTAssertEqual(service.pendingEventCount, 1)
    }

    func testClearQueueDuringFailedRequestDoesNotResurrectEventsAfterReenable() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        TelemetryMockURLProtocol.setRequestHandler { request in
            consent.setEnabled(false)
            service.clearQueue()
            consent.setEnabled(true)
            request.respond(statusCode: 500)
        }

        let handled = await service.sendAndFlush(.appLaunched)

        XCTAssertTrue(handled, "An event discarded by opt-out is intentionally handled")
        XCTAssertEqual(service.pendingEventCount, 0)
        await service.flush()
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)
    }

    func testOptOutDuringFailedRequestAllowsOnlyFinalOptOutEvent() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        TelemetryMockURLProtocol.setRequestHandler { request in
            consent.setEnabled(false)
            service.clearQueue()
            TelemetryMockURLProtocol.setRequestHandler(nil)
            service.send(.telemetryOptedOut)
            request.respond(statusCode: 500)
        }

        _ = await service.sendAndFlush(.appLaunched)
        await service.flush()

        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertEqual(
            TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events).map(\.event),
            [TelemetryEventName.appLaunched.rawValue, TelemetryEventName.telemetryOptedOut.rawValue]
        )
    }

    func testClearQueueInvalidatesSendAndFlushWaitingForAnotherRequest() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        let heldRequest = HeldTelemetryRequest()
        let started = expectation(description: "First request is in flight")
        TelemetryMockURLProtocol.setRequestHandler { request in
            heldRequest.hold(request)
            started.fulfill()
        }
        service.send(.appLaunched)
        let firstFlush = Task { await service.flush() }
        await fulfillment(of: [started], timeout: 2)

        let waiting = expectation(description: "Second event checked consent before waiting")
        consent.observeReads { waiting.fulfill() }
        let secondFlush = Task { await service.sendAndFlush(.dictationStarted(trigger: .hotkey, mode: .hold)) }
        await fulfillment(of: [waiting], timeout: 2)
        consent.observeReads(nil)
        consent.setEnabled(false)
        service.clearQueue()
        consent.setEnabled(true)
        TelemetryMockURLProtocol.setRequestHandler(nil)
        heldRequest.respond()

        await firstFlush.value
        let handled = await secondFlush.value
        XCTAssertTrue(handled)
        XCTAssertEqual(service.pendingEventCount, 0)
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events).map(\.event), ["app_launched"])
    }

    func testClearQueueDuringBatchSkipsRequestsThatHaveNotStarted() async {
        let consent = TelemetryConsent()
        let service = makeService(isEnabled: consent.isEnabled)
        let heldRequest = HeldTelemetryRequest()
        let started = expectation(description: "First request is in flight")
        TelemetryMockURLProtocol.setRequestHandler { request in
            heldRequest.hold(request)
            started.fulfill()
        }
        service.send(.appLaunched)
        let firstFlush = Task { await service.flush() }
        await fulfillment(of: [started], timeout: 2)

        // Holding the first request keeps auto-flushes behind the flush gate,
        // so the next snapshot deterministically contains two batches.
        for _ in 0..<150 {
            service.send(.dictationStarted(trigger: .hotkey, mode: .hold))
        }
        TelemetryMockURLProtocol.setRequestHandler { request in
            consent.setEnabled(false)
            service.clearQueue()
            consent.setEnabled(true)
            request.respond(statusCode: 200)
        }
        heldRequest.respond()
        await firstFlush.value
        await service.flush()

        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().map { $0.events.count }, [1, 100])
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testPermanentRejectionDropsBatchAndReportsUndelivered() async {
        TelemetryMockURLProtocol.statusCode = 400
        let service = makeService()
        let delivered = await service.sendAndFlush(.appLaunched)
        XCTAssertFalse(delivered)
        XCTAssertEqual(service.pendingEventCount, 0)
        await service.flush()
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)
    }

    func testTransientRetryWaitsAndPreservesEventID() async {
        let service = makeService()
        service.now = { Date(timeIntervalSince1970: 100) }
        service.retryJitter = { 1 }
        TelemetryMockURLProtocol.setRequestHandler { request in
            request.respond(statusCode: 429, headers: ["Retry-After": "120"])
        }
        let delivered = await service.sendAndFlush(.appLaunched)
        XCTAssertFalse(delivered)
        await service.flush()
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)
        service.now = { Date(timeIntervalSince1970: 219) }
        await service.flush()
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)
        service.now = { Date(timeIntervalSince1970: 220) }
        TelemetryMockURLProtocol.setRequestHandler(nil)
        await service.flush()
        let events = TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.eventId, events.last?.eventId)
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testBurstDuringOutageDoesNotRepeatedlySendRejectedRequests() async {
        let service = makeService()
        service.now = { Date(timeIntervalSince1970: 100) }
        service.retryJitter = { 1 }
        TelemetryMockURLProtocol.statusCode = 503
        for _ in 0..<150 { service.send(.appLaunched) }
        await service.flush()
        await service.flush()
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)
        XCTAssertEqual(service.pendingEventCount, 150)
        service.clearQueue()
    }

    func testRetryAfterHTTPDateAndMalformedValue() {
        let date = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(TelemetryService.retryAfter("Thu, 01 Jan 1970 00:02:00 GMT", now: date), 120)
        XCTAssertNil(TelemetryService.retryAfter("NaN", now: date))
        XCTAssertNil(TelemetryService.retryAfter("-1", now: date))
    }

    func testTransportPolicySuppressesOptOutRequestsForEnvironmentAndDevelopment() async {
        let cases: [(env: [String: String], debug: Bool, source: String)] = [
            (["MACPARAKEET_TELEMETRY": "0"], false, "dist-xcodebuild-release"),
            (["DO_NOT_TRACK": "1"], false, "dist-xcodebuild-release"),
            (["CI": "true"], false, "dist-xcodebuild-release"),
            ([:], true, "dist-xcodebuild-release"),
            ([:], false, "dev-run-xcodebuild-release"),
        ]
        for policy in cases {
            let service = TelemetryService(
                baseURL: URL(string: "https://localhost:9999")!, session: makeSession(),
                isTransportEligible: {
                    TelemetryPolicy.guiTransportEligible(
                        env: policy.env, isDebug: policy.debug,
                        buildSource: policy.source, version: "0.8.0")
                },
                isEnabled: { false }
            )
            service.clearQueue()
            service.send(.telemetryOptedOut)
            _ = await service.sendAndFlush(.telemetryOptedOut)
            await service.flush()
            service.flushForTermination()
            XCTAssertEqual(service.pendingEventCount, 0)
        }
        XCTAssertTrue(TelemetryMockURLProtocol.recordedPayloads().isEmpty)
    }

    func testEligibleProductionTransportStillSendsFinalConsentOptOut() async {
        let service = TelemetryService(
            baseURL: URL(string: "https://localhost:9999")!, session: makeSession(),
            isTransportEligible: {
                TelemetryPolicy.guiTransportEligible(
                    env: [:], isDebug: false,
                    buildSource: "dist-xcodebuild-release", version: "0.8.0")
            },
            isEnabled: { false }
        )
        service.send(.appLaunched)
        let delivered = await service.sendAndFlush(.telemetryOptedOut)
        XCTAssertTrue(delivered)
        XCTAssertEqual(
            TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events).map(\.event),
            [TelemetryEventName.telemetryOptedOut.rawValue])
    }

    func testGUIDevelopmentPolicyAndConsent() {
        func enabled(
            _ env: [String: String] = [:], debug: Bool = false,
            source: String = "dist-xcodebuild-release", version: String = "0.8.0",
            consent: Bool = true
        ) -> Bool {
            TelemetryPolicy.guiEnabled(
                preferenceEnabled: consent, env: env, isDebug: debug,
                buildSource: source, version: version)
        }
        XCTAssertTrue(enabled())
        XCTAssertFalse(enabled(debug: true))
        XCTAssertFalse(enabled(source: "dev-run-xcodebuild-release"))
        XCTAssertFalse(enabled(version: "0.0.0"))
        XCTAssertFalse(enabled(["CI": "true"]))
        XCTAssertFalse(enabled(["DO_NOT_TRACK": "1"]))
        XCTAssertFalse(enabled(["MACPARAKEET_TELEMETRY": "0"]))
        XCTAssertTrue(enabled(["MACPARAKEET_TELEMETRY": "1", "CI": "true"], debug: true))
        XCTAssertFalse(enabled(["MACPARAKEET_TELEMETRY": "1"], consent: false))
    }

    // MARK: - Queue Limits

    func testMaxQueueSizeEnforced() {
        let service = makeService()
        for i in 0..<250 {
            service.send(.dictationFailed(errorType: "error-\(i)"))
        }
        XCTAssertLessThanOrEqual(service.pendingEventCount, TelemetryService.maxQueueSize)
    }

    // MARK: - Flush

    func testFlushClearsQueue() async {
        let service = makeService()
        service.send(.appLaunched)
        service.send(.dictationStarted(trigger: .hotkey, mode: .persistent))
        XCTAssertEqual(service.pendingEventCount, 2)

        await service.flush()
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testFlushEmptyQueueIsNoOp() async {
        let service = makeService()
        await service.flush()
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testSendAndFlushReturnsTrueWhenDeliverySucceeds() async {
        let service = makeService()

        let delivered = await service.sendAndFlush(.appLaunched)

        XCTAssertTrue(delivered)
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testSendAndFlushReturnsFalseAndRequeuesWhenDeliveryFails() async {
        TelemetryMockURLProtocol.statusCode = 500
        let service = makeService()

        let delivered = await service.sendAndFlush(.appLaunched)

        XCTAssertFalse(delivered)
        XCTAssertEqual(service.pendingEventCount, 1)
    }

    func testFlushSplitsRequestsIntoBatchesOf100() async throws {
        let eventCount = 150
        let service = makeService()
        for i in 0..<eventCount {
            service.send(.dictationFailed(errorType: "error-\(i)"))
        }

        // Allow auto-flush Tasks (triggered at flushThreshold) to complete,
        // then drain any remaining events with an explicit flush.
        try await Task.sleep(nanoseconds: 200_000_000)
        await service.flush()
        try await Task.sleep(nanoseconds: 200_000_000)

        let payloads = TelemetryMockURLProtocol.recordedPayloads()
        XCTAssertFalse(payloads.isEmpty)
        XCTAssertTrue(payloads.allSatisfy { $0.events.count <= TelemetryService.maxBatchSize })

        // Total must equal eventCount. Using a count under maxQueueSize (200)
        // ensures no events are trimmed regardless of auto-flush timing.
        let totalEvents = payloads.reduce(0) { $0 + $1.events.count }
        XCTAssertEqual(totalEvents, eventCount)
    }

    func testTerminationDoesNotRetryRateLimitedOptOutBeforeRetryAfter() async {
        let service = makeService(isEnabled: { false })
        service.now = { Date(timeIntervalSince1970: 100) }
        service.retryJitter = { 1 }
        TelemetryMockURLProtocol.setRequestHandler { request in
            request.respond(statusCode: 429, headers: ["Retry-After": "120"])
        }

        let delivered = await service.sendAndFlush(.telemetryOptedOut)
        XCTAssertFalse(delivered)
        XCTAssertEqual(service.pendingEventCount, 1)
        XCTAssertEqual(TelemetryMockURLProtocol.recordedPayloads().count, 1)

        service.flushForTermination()

        XCTAssertEqual(
            TelemetryMockURLProtocol.recordedPayloads().count, 1,
            "Termination must honor the server retry floor even for the final opt-out event")
        XCTAssertEqual(service.pendingEventCount, 0, "The best-effort termination queue is discarded")
    }

    func testTerminationFlushDoesNotEmitAppQuitWhenTelemetryDisabled() async throws {
        let service = makeService(isEnabled: { false })

        NotificationCenter.default.post(
            name: NSNotification.Name("NSApplicationWillTerminateNotification"),
            object: nil
        )
        let events = try await eventuallyRecordedEvents()
        XCTAssertFalse(events.contains { $0.event == TelemetryEventName.appQuit.rawValue })
        _ = service
    }

    func testTerminationFlushEmitsAppQuitWhenTelemetryEnabled() async throws {
        let service = makeService(isEnabled: { true })

        NotificationCenter.default.post(
            name: NSNotification.Name("NSApplicationWillTerminateNotification"),
            object: nil
        )
        let events = try await eventuallyRecordedEvents()
        XCTAssertTrue(events.contains { $0.event == TelemetryEventName.appQuit.rawValue })
        _ = service
    }

    // MARK: - Event Serialization

    func testEventSerializesToJSON() throws {
        let event = TelemetryEvent(
            spec: .dictationCompleted(
                durationSeconds: 12.5,
                wordCount: 84,
                mode: .persistent,
                speechEngine: "whisper",
                engineVariant: SpeechEnginePreference.defaultWhisperModelVariant,
                language: "KO-kr"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "dictation_completed")
        XCTAssertEqual(json["app_ver"] as? String, "0.4.2")
        XCTAssertEqual(json["os_ver"] as? String, "15.3")
        XCTAssertEqual(json["locale"] as? String, "en-US")
        XCTAssertEqual(json["chip"] as? String, "Apple M1")
        XCTAssertEqual(json["session"] as? String, "test-session")
        XCTAssertEqual(json["surface"] as? String, "gui")
        XCTAssertNotNil(json["event_id"])
        XCTAssertNotNil(json["ts"])
        XCTAssertEqual(props["duration_seconds"], "12.5")
        XCTAssertEqual(props["word_count"], "84")
        XCTAssertEqual(props["mode"], "persistent")
        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], SpeechEnginePreference.defaultWhisperModelVariant)
        XCTAssertEqual(props["language"], "ko")
    }

    func testCLISurfaceSerializesAsCli() throws {
        let event = TelemetryEvent(
            spec: .appLaunched,
            appVer: "2.0.0",
            osVer: "26.4",
            locale: "en_US",
            chip: "Apple M4 Pro",
            session: "cli-session",
            surface: "cli"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["surface"] as? String, "cli")
        XCTAssertEqual(json["app_ver"] as? String, "2.0.0")
    }

    func testUnknownSurfaceDefaultsToGui() throws {
        let event = TelemetryEvent(
            spec: .appLaunched,
            appVer: "2.0.0",
            osVer: "26.4",
            locale: "en_US",
            chip: "Apple M4 Pro",
            session: "bad-surface-session",
            surface: "agent"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["surface"] as? String, "gui")
    }

    func testEventWithoutPropsSerializes() throws {
        let event = TelemetryEvent(
            spec: .appLaunched,
            appVer: "0.4.2",
            osVer: "15.3",
            locale: nil,
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(json["event"] as? String, "app_launched")
        XCTAssertTrue(json["props"] is NSNull || json["props"] == nil)
    }

    func testErrorOccurredOmitsFreeFormDescription() throws {
        let event = TelemetryEvent(
            spec: .errorOccurred(
                domain: "Test",
                code: "42",
                description:
                    "Failed /Users/alice/secret.wav\nvia https://example.com/token?\(String(repeating: "x", count: 600))"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])
        XCTAssertEqual(props["domain"], "Test")
        XCTAssertEqual(props["code"], "42")
        XCTAssertNil(props["description"])
    }

    func testErrorDetailPropsAreOmittedAtSerializationBoundary() throws {
        let rawDetail = "private spoken content without a path, provider credential, or other recognizable pattern"
        let specs: [TelemetryEventSpec] = [
            .dictationFailed(errorType: "runtime", errorDetail: rawDetail),
            .transcriptionFailed(source: .file, stage: .stt, errorType: "runtime", errorDetail: rawDetail),
            .diarizationFailed(source: .meeting, errorType: "runtime", errorDetail: rawDetail),
            .exportFailed(format: "pdf", errorType: "runtime", errorDetail: rawDetail),
            .llmPromptResultFailed(provider: "openai", errorType: "provider", errorDetail: rawDetail),
            .llmChatFailed(provider: "openai", source: .transcriptChat, errorType: "provider", errorDetail: rawDetail),
            .llmTransformFailed(provider: "openai", errorType: "provider", errorDetail: rawDetail),
            .licenseActivationFailed(errorType: "network", errorDetail: rawDetail),
            .restoreFailed(errorType: "network", errorDetail: rawDetail),
            .modelDownloadFailed(errorType: "network", errorDetail: rawDetail),
            .meetingRecordingFailed(errorType: "runtime", errorDetail: rawDetail),
            .meetingRecoveryFailed(
                count: 1,
                source: .settings,
                phases: [.recording],
                errorType: "runtime",
                errorDetail: rawDetail
            ),
        ]

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase

        for spec in specs {
            let event = TelemetryEvent(
                spec: spec,
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "test-session"
            )
            let data = try encoder.encode(event)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let props = try XCTUnwrap(json["props"] as? [String: String])
            let eventName = spec.name.rawValue
            XCTAssertNil(props["error_detail"], eventName)
            XCTAssertNotNil(props["error_type"], eventName)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(rawDetail), eventName)
        }
    }

    func testCrashOmitsFreeFormReasonButKeepsSymbolicationFields() throws {
        let event = TelemetryEvent(
            spec: .crashOccurred(
                crashType: "exception", signal: "exception", name: "NSInternalInconsistencyException",
                crashTimestamp: "1711900000", crashAppVer: "0.7.3", crashOsVer: "15.3",
                uuid: "IMAGE-UUID", slide: "0x100000", reason: "private spoken content",
                stackTrace: "0x1234\n0x5678"
            ),
            appVer: "0.7.3", osVer: "15.3", locale: nil, chip: "Apple M1", session: "test"
        )
        let data = try JSONEncoder().encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])
        XCTAssertNil(props["reason"])
        XCTAssertEqual(props["name"], "NSInternalInconsistencyException")
        XCTAssertEqual(props["uuid"], "IMAGE-UUID")
        XCTAssertEqual(props["slide"], "0x100000")
        XCTAssertEqual(props["stack_trace"], "0x1234\n0x5678")
    }

    func testDiarizationCompletedSerializesSpeakerPriorOnlyWhenPresent() throws {
        let withPrior = TelemetryEvent(
            spec: .diarizationCompleted(
                source: .meeting,
                speakerCount: 2,
                durationSeconds: 3.5,
                speakerPrior: "bounds_1_3"
            ),
            appVer: "0.8.0",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )
        let withoutPrior = TelemetryEvent(
            spec: .diarizationCompleted(source: .file, speakerCount: 2, durationSeconds: 3.5),
            appVer: "0.8.0",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let withPriorProps = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: try encoder.encode(withPrior)) as? [String: Any])?["props"]
                as? [String: String]
        )
        let withoutPriorProps = try XCTUnwrap(
            (JSONSerialization.jsonObject(with: try encoder.encode(withoutPrior)) as? [String: Any])?["props"]
                as? [String: String]
        )

        XCTAssertEqual(withPriorProps["source"], "meeting")
        XCTAssertEqual(withPriorProps["speaker_count"], "2")
        XCTAssertEqual(withPriorProps["speaker_prior"], "bounds_1_3")
        XCTAssertNil(withoutPriorProps["speaker_prior"])
    }

    func testTranscriptionCompletedSerializesDiarizationContext() throws {
        let event = TelemetryEvent(
            spec: .transcriptionCompleted(
                source: .meeting,
                audioDurationSeconds: 90.0,
                processingSeconds: 12.4,
                wordCount: 240,
                speakerCount: 3,
                diarizationRequested: true,
                diarizationApplied: true,
                speechEngine: "whisper",
                engineVariant: SpeechEnginePreference.defaultWhisperModelVariant,
                language: "ja-JP"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["source"], "meeting")
        XCTAssertEqual(props["audio_duration_seconds"], "90.0")
        XCTAssertEqual(props["processing_seconds"], "12.4")
        XCTAssertEqual(props["word_count"], "240")
        XCTAssertEqual(props["speaker_count"], "3")
        XCTAssertEqual(props["diarization_requested"], "true")
        XCTAssertEqual(props["diarization_applied"], "true")
        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], SpeechEnginePreference.defaultWhisperModelVariant)
        XCTAssertEqual(props["language"], "ja")
    }

    func testTranscriptionFailedSerializesStage() throws {
        let event = TelemetryEvent(
            spec: .transcriptionFailed(
                source: .youtube,
                stage: .download,
                errorType: "download_failed"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["source"], "youtube")
        XCTAssertEqual(props["stage"], "download")
        XCTAssertEqual(props["error_type"], "download_failed")
    }

    func testMeetingRecoveryCompletedSerializesSafeProps() throws {
        let event = TelemetryEvent(
            spec: .meetingRecoveryCompleted(
                count: 2,
                durationSeconds: 4.25,
                source: .settings,
                phases: [.recording, .awaitingTranscription]
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "meeting_recovery_completed")
        XCTAssertEqual(props["count"], "2")
        XCTAssertEqual(props["duration_seconds"], "4.2")
        XCTAssertEqual(props["source"], "settings")
        XCTAssertEqual(props["phases"], "recording:1,awaitingTranscription:1")
        XCTAssertNil(props["session_id"])
        XCTAssertNil(props["file_path"])
    }

    func testMeetingRecoveryEventsSerializePhases() throws {
        let phases: [MeetingRecordingLockState] = [.recording, .recording, .awaitingTranscription]
        let specs: [TelemetryEventSpec] = [
            .meetingRecoveryDiscovered(count: 3, source: .launch, phases: phases),
            .meetingRecoveryStarted(count: 3, source: .launch, phases: phases),
            .meetingRecoveryCompleted(count: 3, durationSeconds: 4.25, source: .launch, phases: phases),
            .meetingRecoveryDiscarded(count: 3, source: .settings, phases: phases),
            .meetingRecoveryFailed(count: 3, source: .settings, phases: phases, errorType: "no_audio"),
        ]

        for spec in specs {
            let event = TelemetryEvent(
                spec: spec,
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "test-session"
            )

            XCTAssertEqual(event.props?["phases"], "recording:2,awaitingTranscription:1", spec.name.rawValue)
        }
    }

    func testMeetingRecoveryPhaseSummaryUsesLockStateOrderAndUnknownFallback() {
        XCTAssertEqual(
            TelemetryMeetingRecoveryPhases.aggregate(lockStates: [
                .awaitingTranscription,
                .recording,
                .recording,
            ]),
            "recording:2,awaitingTranscription:1"
        )

        XCTAssertEqual(
            TelemetryMeetingRecoveryPhases.aggregate(rawPhases: [
                "awaitingTranscription",
                "recording",
                "",
                "future_state",
                "recording",
            ]),
            "recording:2,awaitingTranscription:1,unknown:2"
        )
    }

    func testCanonicalOperationSerializesSafeDimensionsOnly() throws {
        let event = TelemetryEvent(
            spec: .transcriptionOperation(
                operationID: "op-123",
                outcome: .success,
                source: .file,
                stage: .postProcessing,
                durationSeconds: 15.8,
                audioDurationSeconds: 90,
                processingSeconds: 12.4,
                wordCount: 240,
                speakerCount: 2,
                diarizationRequested: true,
                diarizationApplied: true,
                inputKind: .audio,
                mediaExtension: "m4a",
                fileSizeBucket: "10_100mb",
                speechEngine: "whisper",
                engineVariant: SpeechEnginePreference.defaultWhisperModelVariant,
                language: "zh-Hant",
                errorType: nil
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "transcription_operation")
        XCTAssertEqual(props["operation_id"], "op-123")
        XCTAssertEqual(props["outcome"], "success")
        XCTAssertEqual(props["source"], "file")
        XCTAssertEqual(props["duration_seconds"], "15.8")
        XCTAssertEqual(props["input_kind"], "audio")
        XCTAssertEqual(props["media_extension"], "m4a")
        XCTAssertEqual(props["file_size_bucket"], "10_100mb")
        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], SpeechEnginePreference.defaultWhisperModelVariant)
        XCTAssertEqual(props["language"], "zh")
        XCTAssertNil(props["file_path"])
        XCTAssertNil(props["file_name"])
        XCTAssertNil(props["source_url"])
        // File ingest has no platform — the prop is absent, which is itself the
        // "this was a local file, not a URL" signal.
        XCTAssertNil(props["platform"])
    }

    func testCanonicalOperationSerializesURLPlatform() throws {
        let event = TelemetryEvent(
            spec: .transcriptionOperation(
                operationID: "op-url",
                outcome: .success,
                source: .youtube,
                stage: .postProcessing,
                durationSeconds: 9.0,
                audioDurationSeconds: 40,
                processingSeconds: 7.0,
                wordCount: 120,
                speakerCount: nil,
                diarizationRequested: false,
                diarizationApplied: false,
                inputKind: .media,
                mediaExtension: nil,
                fileSizeBucket: nil,
                speechEngine: "parakeet",
                engineVariant: nil,
                language: "en",
                errorType: nil,
                platform: .tiktok
            ),
            appVer: "0.6.21",
            osVer: "26.5",
            locale: "en-US",
            chip: "Apple M4 Pro",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        // `source` stays the yt-dlp lineage; `platform` is the new sub-dimension
        // that distinguishes the actual site within URL ingests.
        XCTAssertEqual(props["source"], "youtube")
        XCTAssertEqual(props["platform"], "tiktok")
        // Privacy: only the low-cardinality bucket, never the raw link.
        XCTAssertNil(props["source_url"])
    }

    func testURLPlatformBucketsRecognizedHostsAndTail() {
        XCTAssertEqual(TelemetryURLPlatform(.tiktok), .tiktok)
        XCTAssertEqual(TelemetryURLPlatform(.youtube), .youtube)
        // Snake-case for the multi-word brand, matching the telemetry convention.
        XCTAssertEqual(TelemetryURLPlatform(.applePodcasts).rawValue, "apple_podcasts")
        // A transcribable-but-unrecognized link (yt-dlp's long tail) → `other`.
        XCTAssertEqual(TelemetryURLPlatform(nil), .other)
    }

    func testDictationURLTriggerSerializesOnlyBoundedMetadata() throws {
        let event = TelemetryEvent(
            spec: .dictationStarted(trigger: .urlControl, mode: .persistent),
            appVer: "test", osVer: "test", locale: "en-US", chip: "test", session: "test"
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])
        XCTAssertEqual(props, ["trigger": "url_control", "mode": "persistent"])
    }

    func testCanonicalOperationBucketsUnknownEngineVariant() throws {
        let event = TelemetryEvent(
            spec: .dictationOperation(
                operationID: "op-dict",
                outcome: .success,
                trigger: .hotkey,
                mode: .persistent,
                durationSeconds: 3.2,
                wordCount: 10,
                errorType: nil,
                speechEngine: "whisper",
                engineVariant: "/Users/example/local-models/private-variant",
                language: "/Users/example/private-language"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], "custom")
        XCTAssertNil(props["language"])
    }

    func testCanonicalOperationPassesFirstPartyEngineVariantsVerbatim() throws {
        // First-party fixed build / policy ids are privacy-safe enum raw values
        // and must serialize verbatim so variant adoption can be measured;
        // anything else still buckets to "custom".
        let cases: [(input: String, expected: String)] = [
            (ParakeetModelVariant.v2.rawValue, "v2"),
            (ParakeetModelVariant.v3.rawValue, "v3"),
            (ParakeetModelVariant.unified.rawValue, "unified"),
            (NemotronModelVariant.multilingual1120.rawValue, "multilingual-1120ms"),
            (NemotronModelVariant.english1120.rawValue, "english-1120ms"),
            (CohereTranscribeEngine.ComputePolicy.ane.rawValue, "ane"),
            (CohereTranscribeEngine.ComputePolicy.gpu.rawValue, "gpu"),
            ("2.0-nano-ane", "2.0-nano-ane"),
            ("2.0-nano-gpu", "2.0-nano-gpu"),
            ("2.0-ane", "2.0-ane"),
            ("2.0-gpu", "2.0-gpu"),
            ("my-custom-model", "custom"),
        ]

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase

        for (input, expected) in cases {
            let event = TelemetryEvent(
                spec: .dictationOperation(
                    operationID: "op-dict",
                    outcome: .success,
                    trigger: .hotkey,
                    mode: .persistent,
                    durationSeconds: 3.2,
                    wordCount: 10,
                    errorType: nil,
                    speechEngine: "parakeet",
                    engineVariant: input,
                    language: nil
                ),
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "test-session"
            )

            let data = try encoder.encode(event)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let props = try XCTUnwrap(json["props"] as? [String: String])

            XCTAssertEqual(props["engine_variant"], expected, "engine_variant for input \(input)")
        }
    }

    func testSettingChangedSerializesCohereLanguageSetting() throws {
        let event = TelemetryEvent(
            spec: .settingChanged(setting: .cohereLanguage),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["setting"], "cohere_language")
        XCTAssertNil(props["value"])
    }

    func testSettingChangedSerializesTranscriptionSpeechEngine() throws {
        let event = TelemetryEvent(
            spec: .settingChanged(setting: .transcriptionSpeechEngine, value: "cohere"),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["setting"], "transcription_speech_engine")
        XCTAssertEqual(props["value"], "cohere")
    }

    func testSettingChangedSerializesSafeValueWhenProvided() throws {
        let event = TelemetryEvent(
            spec: .settingChanged(setting: .meetingRecordingPill, value: "true"),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["setting"], "meeting_recording_pill")
        XCTAssertEqual(props["value"], "true")
    }

    func testDictationOperationSerializesCancelReason() throws {
        let event = TelemetryEvent(
            spec: .dictationOperation(
                operationID: "op-dict-cancel",
                outcome: .cancelled,
                trigger: .hotkey,
                mode: .hold,
                durationSeconds: 0.4,
                wordCount: nil,
                errorType: nil,
                cancelReason: .escape
            ),
            appVer: "0.6.2",
            osVer: "15.5",
            locale: "en-US",
            chip: "Apple M4",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "dictation_operation")
        XCTAssertEqual(props["outcome"], "cancelled")
        XCTAssertEqual(props["cancel_reason"], "escape")
        XCTAssertNil(props["error_type"])
        XCTAssertNil(props["capture_ms"])
        XCTAssertNil(props["transcribe_ms"])
    }

    func testDictationInsertSerializesPhaseMilliseconds() throws {
        let event = TelemetryEvent(
            spec: .dictationInsert(
                operationID: "op-dict",
                captureMs: 40,
                transcribeMs: 80,
                pasteMs: 20,
                e2eMs: 140
            ),
            appVer: "0.8.3",
            osVer: "15.5",
            locale: "en-US",
            chip: "Apple M4",
            session: "test-session"
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])
        XCTAssertEqual(json["event"] as? String, "dictation_insert")
        XCTAssertEqual(props["operation_id"], "op-dict")
        XCTAssertEqual(props["capture_ms"], "40")
        XCTAssertEqual(props["transcribe_ms"], "80")
        XCTAssertEqual(props["paste_ms"], "20")
        XCTAssertEqual(props["e2e_ms"], "140")
    }

    func testModelOperationSerializesSafeLifecycleDimensions() throws {
        let context = ObservabilityOperationContext(
            operationID: "model-op",
            workflowID: "workflow-1",
            parentOperationID: "parent-1"
        )
        let event = TelemetryEvent(
            spec: .modelOperation(
                operationID: context.operationID,
                operationContext: context,
                action: .download,
                outcome: .success,
                stage: .download,
                modelKind: .whisperSTT,
                speechEngine: .whisper,
                engineVariant: "/Users/alice/private-whisper-model",
                durationSeconds: 42.4,
                errorType: nil
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "model_operation")
        XCTAssertEqual(props["operation_id"], "model-op")
        XCTAssertEqual(props["workflow_id"], "workflow-1")
        XCTAssertEqual(props["parent_operation_id"], "parent-1")
        XCTAssertEqual(props["action"], "download")
        XCTAssertEqual(props["outcome"], "success")
        XCTAssertEqual(props["stage"], "download")
        XCTAssertEqual(props["model_kind"], "whisper_stt")
        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], "custom")
        XCTAssertEqual(props["duration_seconds"], "42.4")
        XCTAssertNil(props["model_path"])
    }

    func testModelBreadcrumbsSerializeEngineDimensions() throws {
        let specs: [(TelemetryEventSpec, String)] = [
            (
                .modelLoaded(
                    loadTimeSeconds: 2.5,
                    modelKind: .whisperSTT,
                    speechEngine: .whisper,
                    engineVariant: SpeechEnginePreference.defaultWhisperModelVariant
                ),
                "model_loaded"
            ),
            (
                .modelDownloadStarted(
                    modelKind: .whisperSTT,
                    speechEngine: .whisper,
                    engineVariant: SpeechEnginePreference.defaultWhisperModelVariant
                ),
                "model_download_started"
            ),
            (
                .modelDownloadCompleted(
                    durationSeconds: 30,
                    modelKind: .whisperSTT,
                    speechEngine: .whisper,
                    engineVariant: SpeechEnginePreference.defaultWhisperModelVariant
                ),
                "model_download_completed"
            ),
            (
                .modelDownloadFailed(
                    errorType: "network",
                    modelKind: .whisperSTT,
                    speechEngine: .whisper,
                    engineVariant: "/Users/alice/private-whisper-model"
                ),
                "model_download_failed"
            ),
        ]

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase

        for (spec, eventName) in specs {
            let event = TelemetryEvent(
                spec: spec,
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "test-session"
            )
            let data = try encoder.encode(event)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let props = try XCTUnwrap(json["props"] as? [String: String])

            XCTAssertEqual(json["event"] as? String, eventName)
            XCTAssertEqual(props["model_kind"], "whisper_stt")
            XCTAssertEqual(props["speech_engine"], "whisper")
            if eventName == "model_download_failed" {
                XCTAssertEqual(props["engine_variant"], "custom")
            } else {
                XCTAssertEqual(props["engine_variant"], SpeechEnginePreference.defaultWhisperModelVariant)
            }
            XCTAssertNil(props["model_path"])
        }
    }

    func testSpeechEngineSwitchOperationSerializesBlockedReason() throws {
        let event = TelemetryEvent(
            spec: .speechEngineSwitchOperation(
                operationID: "switch-op",
                fromEngine: .parakeet,
                toEngine: .whisper,
                outcome: .unavailable,
                durationSeconds: 0.1,
                blockedReason: .modelNotDownloaded,
                errorType: "model_not_downloaded",
                wasCold: true
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "speech_engine_switch_operation")
        XCTAssertEqual(props["operation_id"], "switch-op")
        XCTAssertEqual(props["from_engine"], "parakeet")
        XCTAssertEqual(props["to_engine"], "whisper")
        XCTAssertEqual(props["outcome"], "unavailable")
        XCTAssertEqual(props["duration_seconds"], "0.1")
        XCTAssertEqual(props["blocked_reason"], "model_not_downloaded")
        XCTAssertEqual(props["error_type"], "model_not_downloaded")
        XCTAssertEqual(props["was_cold"], "true")
    }

    func testOperationContextSerializesWorkflowParentAndStage() throws {
        let context = ObservabilityOperationContext(
            operationID: "op-meeting",
            workflowID: "workflow-123",
            parentOperationID: "op-cli",
            startedAt: Date(timeIntervalSince1970: 0)
        )
        let event = TelemetryEvent(
            spec: .meetingOperation(
                operationID: context.operationID,
                operationContext: context,
                outcome: .failure,
                trigger: .calendarAutoStart,
                stage: .permissions,
                durationSeconds: nil,
                liveWordCount: nil,
                liveTranscriptLagged: nil,
                microphoneTrackPresent: nil,
                systemTrackPresent: nil,
                notesUsed: nil,
                notesLengthBucket: nil,
                errorType: "permission_denied"
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "meeting_operation")
        XCTAssertEqual(props["operation_id"], "op-meeting")
        XCTAssertEqual(props["workflow_id"], "workflow-123")
        XCTAssertEqual(props["parent_operation_id"], "op-cli")
        XCTAssertEqual(props["stage"], "permissions")
        XCTAssertEqual(props["error_type"], "permission_denied")
    }

    func testDictationOperationDoesNotSerializeDeviceNameOrUID() throws {
        let device = RecordingDeviceInfo(
            deviceName: "Alice's Custom Microphone",
            transport: "bluetooth",
            subTransport: nil,
            sampleRate: 48_000,
            channels: 1,
            fallbackUsed: false,
            deviceUID: "secret-device-uid",
            requestedDeviceUID: "secret-requested-uid"
        )
        let event = TelemetryEvent(
            spec: .dictationOperation(
                operationID: "op-dict",
                outcome: .success,
                trigger: .hotkey,
                mode: .persistent,
                durationSeconds: 2.4,
                wordCount: 10,
                errorType: nil,
                device: device
            ),
            appVer: "0.4.2",
            osVer: "15.3",
            locale: "en-US",
            chip: "Apple M1",
            session: "test-session"
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(props["device_transport"], "bluetooth")
        XCTAssertEqual(props["device_selected"], "true")
        XCTAssertNil(props["device_name"])
        XCTAssertNil(props["device_uid"])
        XCTAssertNil(props["requested_device_uid"])
    }

    func testFirstLoadCaptionTelemetryUsesSnakeCaseProps() {
        let shown = TelemetryEventSpec.dictationFirstLoadCaptionShown(firstInstall: true)
        XCTAssertEqual(shown.props?["first_install"], "true")
        XCTAssertNil(shown.props?["firstInstall"])

        let duration = TelemetryEventSpec.dictationFirstLoadCaptionDuration(durationMs: 8200, outcome: "success")
        XCTAssertEqual(duration.props?["duration_ms"], "8200")
        XCTAssertEqual(duration.props?["outcome"], "success")
        XCTAssertNil(duration.props?["durationMs"])
    }

    func testTransformFailureCanRepresentCaptureFailures() {
        let failed = TelemetryEventSpec.transformFailed(
            transformName: .polish,
            reason: .captureFailed
        )

        XCTAssertEqual(failed.props?["transform_name"], "polish")
        XCTAssertEqual(failed.props?["reason"], "capture_failed")
    }

    func testTransformOperationPropsArePrivacySafeWideEvent() {
        let context = ObservabilityOperationContext(
            operationID: "op-transform",
            workflowID: "wf-transform",
            parentOperationID: "op-parent",
            startedAt: Date(timeIntervalSince1970: 0)
        )
        let operation = TelemetryEventSpec.transformOperation(
            operationID: context.operationID,
            operationContext: context,
            outcome: .failure,
            transformName: .custom,
            stage: .capture,
            capturePath: .clipboard,
            replacePath: nil,
            durationSeconds: 1.25,
            llmMs: nil,
            totalMs: nil,
            errorType: .captureFailed
        )
        let props = operation.props

        XCTAssertEqual(operation.name, .transformOperation)
        XCTAssertEqual(props?["operation_id"], "op-transform")
        XCTAssertEqual(props?["workflow_id"], "wf-transform")
        XCTAssertEqual(props?["parent_operation_id"], "op-parent")
        XCTAssertEqual(props?["outcome"], "failure")
        XCTAssertEqual(props?["transform_name"], "custom")
        XCTAssertEqual(props?["stage"], "capture")
        XCTAssertEqual(props?["capture_path"], "clipboard")
        XCTAssertEqual(props?["duration_seconds"], "1.2")
        XCTAssertEqual(props?["error_type"], "capture_failed")
        XCTAssertNil(props?["reason"])
        XCTAssertNil(props?["replace_path"])
        XCTAssertNil(props?["prompt"])
        XCTAssertNil(props?["input_text"])
        XCTAssertNil(props?["output_text"])
    }

    // MARK: - App Category (privacy-safe bucketing)

    func testAppCategoryMapsKnownBundleIdentifiersToBuckets() {
        let cases: [(String, TelemetryAppCategory)] = [
            ("com.apple.Safari", .browser),
            ("com.google.Chrome", .browser),
            ("com.google.Chrome.canary", .browser),  // prefix match
            ("company.thebrowser.Browser", .browser),  // Arc
            ("com.tinyspeck.slackmacgap", .messaging),  // Slack
            ("com.hnc.Discord", .messaging),
            ("com.apple.mail", .email),
            ("com.microsoft.Outlook", .email),
            ("md.obsidian", .notes),
            ("com.apple.Notes", .notes),
            ("com.apple.iWork.Pages", .docs),
            ("com.microsoft.Word", .docs),
            ("com.apple.dt.Xcode", .code),
            ("com.microsoft.VSCode", .code),
            ("com.microsoft.VSCodeInsiders", .code),  // prefix match
            ("com.jetbrains.intellij", .code),  // prefix match
            ("com.todesktop.230313mzl4w4u92", .code),  // Cursor
            ("com.google.android.studio", .code),
            ("com.apple.Terminal", .terminal),
            ("com.googlecode.iterm2", .terminal),
        ]
        for (bundleID, expected) in cases {
            XCTAssertEqual(
                TelemetryAppCategory(bundleIdentifier: bundleID),
                expected,
                "Expected \(bundleID) -> \(expected.rawValue)"
            )
        }
    }

    func testAppCategoryMapsUnknownAndEmptyToOther() {
        XCTAssertEqual(TelemetryAppCategory(bundleIdentifier: nil), .other)
        XCTAssertEqual(TelemetryAppCategory(bundleIdentifier: ""), .other)
        XCTAssertEqual(TelemetryAppCategory(bundleIdentifier: "   "), .other)
        XCTAssertEqual(TelemetryAppCategory(bundleIdentifier: "com.example.SomeNicheApp"), .other)
        // Our own app is not a meaningful external target.
        XCTAssertEqual(TelemetryAppCategory(bundleIdentifier: "com.macparakeet"), .other)
    }

    func testActivationWindowBucketsSecondsCoarsely() {
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 0), .underMinute)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 59), .underMinute)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 60), .underHour)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 3_599), .underHour)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 3_600), .underDay)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 86_399), .underDay)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 86_400), .underWeek)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 604_799), .underWeek)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: 604_800), .overWeek)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: nil), .unknown)
        XCTAssertEqual(TelemetryActivationWindow(secondsSinceOnboarding: -5), .unknown)
    }

    func testDictationCompletedSerializesAppCategoryButOmitsWhenNil() {
        let withCategory = TelemetryEventSpec.dictationCompleted(
            durationSeconds: 5.0,
            wordCount: 12,
            mode: .hold,
            appCategory: .messaging
        )
        XCTAssertEqual(withCategory.props?["app_category"], "messaging")

        let withoutCategory = TelemetryEventSpec.dictationCompleted(
            durationSeconds: 5.0,
            wordCount: 12,
            mode: .hold
        )
        XCTAssertNil(withoutCategory.props?["app_category"])
    }

    func testTransformExecutedSerializesAppCategoryButOmitsWhenNil() {
        let withCategory = TelemetryEventSpec.transformExecuted(
            transformName: .polish,
            capturePath: .ax,
            replacePath: .clipboardPaste,
            llmMs: 1200,
            totalMs: 1500,
            appCategory: .code
        )
        XCTAssertEqual(withCategory.props?["app_category"], "code")

        let withoutCategory = TelemetryEventSpec.transformExecuted(
            transformName: .polish,
            capturePath: .ax,
            replacePath: .clipboardPaste,
            llmMs: 1200,
            totalMs: 1500
        )
        XCTAssertNil(withoutCategory.props?["app_category"])
    }

    func testFirstDictationCompletedSerializesActivationWindow() {
        let event = TelemetryEvent(
            spec: .firstDictationCompleted(activationWindow: .underHour),
            appVer: "0.6.9",
            osVer: "15.4",
            locale: "en-US",
            chip: "Apple M4",
            session: "session"
        )

        XCTAssertEqual(event.event, "first_dictation_completed")
        XCTAssertEqual(event.props?["activation_window"], "under_1h")
        XCTAssertEqual(Set(event.props?.keys ?? Dictionary<String, String>().keys), ["activation_window"])
    }

    func testVADModelPrepSerializesOutcome() {
        let cases: [(TelemetryVADModelPrepOutcome, String)] = [
            (.prepared, "prepared"),
            (.failed, "failed"),
            (.alreadyCached, "already_cached"),
        ]
        for (outcome, expected) in cases {
            let event = TelemetryEvent(
                spec: .vadModelPrep(outcome: outcome),
                appVer: "0.6.9",
                osVer: "15.4",
                locale: "en-US",
                chip: "Apple M4",
                session: "session"
            )
            XCTAssertEqual(event.event, "vad_model_prep")
            XCTAssertEqual(event.props?["outcome"], expected)
            XCTAssertEqual(Set(event.props?.keys ?? Dictionary<String, String>().keys), ["outcome"])
        }
    }

    func testMicStallDetectedSerializesSignatureAndElapsedTime() {
        let event = TelemetryEvent(
            spec: .micStallDetected(signature: .micSilent, elapsedMs: 3_250),
            appVer: "0.6.9",
            osVer: "15.4",
            locale: "en-US",
            chip: "Apple M4",
            session: "session"
        )

        XCTAssertEqual(event.event, "mic_stall_detected")
        XCTAssertEqual(event.props?["signature"], "mic_silent")
        XCTAssertEqual(event.props?["elapsed_ms"], "3250")
        XCTAssertEqual(event.props?["stall_count"], "1")
        XCTAssertEqual(
            Set(event.props?.keys ?? Dictionary<String, String>().keys), ["signature", "elapsed_ms", "stall_count"])
    }

    func testMicStallDetectedSerializesSummaryShape() {
        let event = TelemetryEvent(
            spec: .micStallDetected(stallCount: 245, totalStalledSeconds: 73.6),
            appVer: "0.6.9",
            osVer: "15.4",
            locale: "en-US",
            chip: "Apple M4",
            session: "session"
        )

        XCTAssertEqual(event.event, "mic_stall_detected")
        XCTAssertNil(event.props?["signature"])
        XCTAssertNil(event.props?["elapsed_ms"])
        XCTAssertEqual(event.props?["stall_count"], "245")
        XCTAssertEqual(event.props?["total_stalled_seconds"], "73.6")
    }

    func testHistorySearchedSerializesResultCountBucketOnly() {
        let event = TelemetryEvent(
            spec: .historySearched(resultCountBucket: "2_5"),
            appVer: "0.6.9",
            osVer: "15.4",
            locale: "en-US",
            chip: "Apple M4",
            session: "session"
        )

        XCTAssertEqual(event.event, "history_searched")
        XCTAssertEqual(event.props?["result_count"], "2_5")
        XCTAssertNil(event.props?["query"])
    }

    func testFeedbackOperationSerializesAttachmentFlags() {
        let event = TelemetryEvent(
            spec: .feedbackOperation(
                operationID: "op-feedback",
                category: "bug",
                outcome: .success,
                durationSeconds: 0.6,
                screenshotAttached: true,
                diagnosticLogAttached: true,
                systemInfoIncluded: true,
                errorType: nil
            ),
            appVer: "0.6.18",
            osVer: "26.5",
            locale: "en-US",
            chip: "Apple M1 Max",
            session: "session"
        )

        XCTAssertEqual(event.event, "feedback_operation")
        XCTAssertEqual(event.props?["screenshot_attached"], "true")
        XCTAssertEqual(event.props?["diagnostic_log_attached"], "true")
        XCTAssertEqual(event.props?["system_info_included"], "true")
    }

    func testImplementedContractCoversEveryTypedEventName() {
        XCTAssertEqual(
            Set(TelemetryEventName.allCases),
            TelemetryImplementedContract.implementedEventNames
        )
    }

    func testImplementedContractRequiredPropsArePresent() {
        for event in sampleEvents() {
            let requiredProps = TelemetryImplementedContract.requiredProps[event.name] ?? []
            let propKeys = Set(event.props?.keys ?? Dictionary<String, String>().keys)
            XCTAssertTrue(
                requiredProps.isSubset(of: propKeys),
                "Missing required props for \(event.name.rawValue): \(requiredProps.subtracting(propKeys))"
            )
        }
    }

    func testAudioEngineLifecycleEnvelopePreservesSlowDiagnosticSemantics() throws {
        let snapshot = sampleAudioEngineLifecycle()
        let event = TelemetryEvent(
            spec: .audioEngineLifecycle(snapshot), appVer: "0.8.0", osVer: "26.0",
            locale: "en-US", chip: "Apple M1", session: "test-session"
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(event)) as? [String: Any])
        XCTAssertEqual(json["event"] as? String, "audio_engine_lifecycle")
        let props = try XCTUnwrap(json["props"] as? [String: String])
        XCTAssertEqual(props, snapshot.props)
        XCTAssertEqual(props["outcome"], "slow")
        XCTAssertNil(props["operation_id"], "Engine diagnostics must not pretend to be product operation outcomes")
        XCTAssertNotNil(json["event_id"], "Delivery deduplication remains distinct from attempt correlation")
    }

    func testQueuedEventsCarrySanitizedBuildProvenance() throws {
        let event = TelemetryEvent(
            spec: .appLaunched, appVer: "0.8.0", osVer: "26.0",
            locale: "en-US", chip: "Apple M4", session: "test-session",
            gitCommit: Observability.sanitizedGitCommit("CA13604B4C7B"),
            buildNumber: Observability.sanitizedBuildNumber("20260913.1")
        )
        XCTAssertEqual(event.props?["git_commit"], "ca13604b4c7b")
        XCTAssertEqual(event.props?["build_number"], "20260913.1")
        XCTAssertEqual(Observability.sanitizedGitCommit("/Users/me/secret"), "unknown")
        XCTAssertEqual(Observability.sanitizedBuildNumber("build number with space"), "unknown")
    }

    func testMeetingOperationSerializesCaptureStartCompleted() {
        let event = TelemetryEventSpec.meetingOperation(
            operationID: "op-meeting",
            outcome: .failure,
            trigger: .manual,
            stage: .startRecording,
            durationSeconds: 12.5,
            liveWordCount: nil,
            liveTranscriptLagged: nil,
            microphoneTrackPresent: nil,
            systemTrackPresent: nil,
            notesUsed: nil,
            notesLengthBucket: nil,
            errorType: "timeout",
            captureStartCompleted: false
        )
        XCTAssertEqual(event.props?["capture_start_completed"], "false")
        XCTAssertEqual(event.props?["stage"], "start_recording")
    }

    func testBuildProvenanceKeepsSampleEventsUnderIngestionPropCeiling() {
        for spec in sampleEvents() {
            let event = TelemetryEvent(
                spec: spec, appVer: "0.8.0", osVer: "26.0",
                locale: "en-US", chip: "Apple M4", session: "test-session",
                gitCommit: "ca13604b4c7b",
                buildNumber: "20260913.1"
            )
            XCTAssertLessThanOrEqual(
                event.props?.count ?? 0, 40,
                "Provenance must not push \(spec.name.rawValue) over the Worker 40-prop limit"
            )
            XCTAssertEqual(event.props?["git_commit"], "ca13604b4c7b")
            XCTAssertEqual(event.props?["build_number"], "20260913.1")
        }
    }

    func testMeetingOperationSerializesCaptureFactsWithoutTrackClaims() {
        let event = TelemetryEventSpec.meetingOperation(
            operationID: "op-meeting",
            outcome: .failure,
            trigger: .manual,
            stage: .stopRecording,
            durationSeconds: 428,
            liveWordCount: 0,
            liveTranscriptLagged: false,
            microphoneTrackPresent: nil,
            systemTrackPresent: nil,
            notesUsed: nil,
            notesLengthBucket: nil,
            errorType: "no_audio_captured",
            captureStartCompleted: true,
            captureDiagnostics: MeetingCaptureDiagnostics(
                captureStartCompleted: false,
                sourceMode: .microphoneAndSystem,
                elapsedSeconds: 428,
                microphoneFrames: 0,
                systemFrames: 16_000
            )
        )
        XCTAssertEqual(
            event.props?["capture_start_completed"], "false", "Measured facts win over an output-derived fallback")
        XCTAssertEqual(event.props?["capture_source_mode"], "microphone_and_system")
        XCTAssertEqual(event.props?["microphone_frames"], "0")
        XCTAssertEqual(event.props?["system_frames"], "16000")
        XCTAssertNil(event.props?["microphone_track_present"])
        XCTAssertNil(event.props?["system_track_present"])
        XCTAssertLessThanOrEqual(event.props?.count ?? 0, 38, "Leave room for two build provenance properties")
    }

    func testHotkeyCustomizedPropsUseStructuralCategoriesOnly() {
        let cases: [(TelemetryHotkeySurface, TelemetryHotkeyKind, String, String)] = [
            (.dictation, .disabled, "dictation", "disabled"),
            (.pushToTalk, .modifier, "push_to_talk", "modifier"),
            (.meeting, .modifier, "meeting", "modifier"),
            (.fileTranscription, .keyCode, "file_transcription", "key_code"),
            (.youtubeTranscription, .chord, "youtube_transcription", "chord"),
            (.dictationAIPolish, .modifier, "dictation_ai_polish", "modifier"),
        ]

        for (surface, kind, expectedSurface, expectedKind) in cases {
            let event = TelemetryEvent(
                spec: .hotkeyCustomized(surface: surface, kind: kind),
                appVer: "0.6.3",
                osVer: "15.4",
                locale: "en-US",
                chip: "Apple M4",
                session: "session"
            )

            XCTAssertEqual(event.props?["surface"], expectedSurface)
            XCTAssertEqual(event.props?["kind"], expectedKind)
            XCTAssertEqual(Set(event.props?.keys ?? Dictionary<String, String>().keys), ["surface", "kind"])
        }
    }

    // MARK: - Session UUID

    func testSessionIdMatchesSharedProcessIdentityAcrossInstances() async {
        let service1 = makeService()
        let service2 = makeService()

        service1.send(.appLaunched)
        service2.send(.appLaunched)
        await service1.flush()
        await service2.flush()

        let payloads = TelemetryMockURLProtocol.recordedPayloads()
        let sessions = Set(payloads.flatMap(\.events).map(\.session))
        XCTAssertGreaterThanOrEqual(payloads.flatMap(\.events).count, 2)
        XCTAssertEqual(sessions, [Observability.processSessionID])
        XCTAssertNotNil(UUID(uuidString: Observability.processSessionID))
    }

    // MARK: - Payload Encoding

    func testPayloadEncodesCorrectly() throws {
        let events = [
            TelemetryEvent(
                spec: .appLaunched,
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "s1"
            ),
            TelemetryEvent(
                spec: .dictationStarted(trigger: .hotkey, mode: .persistent),
                appVer: "0.4.2",
                osVer: "15.3",
                locale: "en-US",
                chip: "Apple M1",
                session: "s1"
            ),
        ]
        let payload = TelemetryPayload(events: events)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(payload)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let eventsArray = try XCTUnwrap(json["events"] as? [[String: Any]])

        XCTAssertEqual(eventsArray.count, 2)
        XCTAssertEqual(eventsArray[0]["event"] as? String, "app_launched")
        XCTAssertEqual(eventsArray[1]["event"] as? String, "dictation_started")
    }

    // MARK: - NoOp Implementation

    func testNoOpServiceDoesNothing() async {
        let service = NoOpTelemetryService()
        service.send(.appLaunched)
        service.send(.dictationStarted(trigger: .hotkey, mode: .hold))
        let handled = await service.sendAndFlush(.appLaunched)
        XCTAssertTrue(handled)
        await service.flush()
    }

    // MARK: - Static Telemetry Wrapper

    func testStaticTelemetryConfigureAndSend() {
        let service = makeService()
        Telemetry.configure(service)
        Telemetry.send(.appLaunched)
        XCTAssertEqual(service.pendingEventCount, 1)
    }

    func testStaticTelemetryClearQueue() {
        let service = makeService()
        Telemetry.configure(service)
        Telemetry.send(.appLaunched)
        Telemetry.clearQueue()
        XCTAssertEqual(service.pendingEventCount, 0)
    }

    func testStaticTelemetrySendBeforeConfigureIsNoOp() {
        Telemetry.configure(NoOpTelemetryService())
        Telemetry.send(.appLaunched)
    }

    // MARK: - AppPreferences

    func testTelemetryEnabledDefault() {
        let suiteName = makeIsolatedDefaultsSuite("test-telemetry-")
        let defaults = UserDefaults(suiteName: suiteName)!
        XCTAssertTrue(AppPreferences.isTelemetryEnabled(defaults: defaults))
    }

    func testTelemetryEnabledRespectsUserChoice() {
        let suiteName = makeIsolatedDefaultsSuite("test-telemetry-")
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(false, forKey: AppPreferences.telemetryEnabledKey)
        XCTAssertFalse(AppPreferences.isTelemetryEnabled(defaults: defaults))
    }

    func testCrashOccurredStackTracePropFitsTelemetryIngestLimit() {
        let stackTrace = String(repeating: "A", count: TelemetryEventSpec.maxCrashStackTraceCharacters + 500)

        let event = TelemetryEventSpec.crashOccurred(
            crashType: "signal",
            signal: "11",
            name: "SIGSEGV",
            crashTimestamp: "1711900000",
            crashAppVer: "0.5.1",
            crashOsVer: "15.3.1",
            uuid: "A1B2C3D4",
            slide: "0x100000",
            reason: nil,
            stackTrace: stackTrace
        )

        let props = event.props ?? [:]
        XCTAssertEqual(props["stack_trace"]?.count, TelemetryEventSpec.maxCrashStackTraceCharacters)
    }

    private func sampleAudioEngineLifecycle() -> AudioEngineLifecycleSnapshot {
        AudioEngineLifecycleSnapshot(
            attemptID: "1c1e5746-0a59-45c3-a365-44a931000001", operation: .start, scope: nil, outcome: .slow,
            phase: .startEngine, elapsedMilliseconds: 5_000, phaseMilliseconds: 4_800,
            attemptCount: 1, prepared: false, vpioEnabled: false, bufferSize: 512,
            routeSource: "selected", transport: "usb", lastErrorType: nil, lastErrorPhase: nil,
            wasSlow: true, phaseDurationsMilliseconds: [.queueWait: 200, .startEngine: 4_800],
            workflowID: nil, consumer: nil
        )
    }

    private func sampleEvents() -> [TelemetryEventSpec] {
        [
            .audioEngineLifecycle(sampleAudioEngineLifecycle()),
            .appLaunched,
            .appQuit(sessionDurationSeconds: 12.5),
            .dictationStarted(trigger: .hotkey, mode: .persistent),
            .dictationCompleted(durationSeconds: 12.5, wordCount: 84, mode: .persistent),
            .firstDictationCompleted(activationWindow: .underMinute),
            .dictationCancelled(durationSeconds: 1.5, reason: .escape),
            .dictationEmpty(durationSeconds: 1.5),
            .dictationFailed(errorType: "network"),
            .dictationOperation(
                operationID: "op-dict",
                outcome: .success,
                trigger: .hotkey,
                mode: .persistent,
                durationSeconds: 12.5,
                wordCount: 84,
                errorType: nil,
                captureMs: 40,
                transcribeMs: 80
            ),
            .dictationInsert(
                operationID: "op-dict",
                captureMs: 40,
                transcribeMs: 80,
                pasteMs: 20,
                e2eMs: 140
            ),
            .dictationFirstLoadCaptionShown(firstInstall: true),
            .dictationFirstLoadCaptionDuration(durationMs: 8200, outcome: "success"),
            .transcriptionStarted(source: .file, audioDurationSeconds: 30.0),
            .transcriptionCompleted(
                source: .dragDrop,
                audioDurationSeconds: 30.0,
                processingSeconds: 2.4,
                wordCount: 120,
                speakerCount: 2,
                diarizationRequested: true,
                diarizationApplied: true
            ),
            .transcriptionCancelled(source: .youtube, audioDurationSeconds: 45.0, stage: .stt),
            .transcriptionFailed(source: .file, stage: .audioConversion, errorType: "transcribe"),
            .transcriptionOperation(
                operationID: "op-transcription",
                outcome: .success,
                source: .dragDrop,
                stage: .postProcessing,
                durationSeconds: 2.9,
                audioDurationSeconds: 30.0,
                processingSeconds: 2.4,
                wordCount: 120,
                speakerCount: 2,
                diarizationRequested: true,
                diarizationApplied: true,
                inputKind: .audio,
                mediaExtension: "mp3",
                fileSizeBucket: "1_10mb",
                errorType: nil
            ),
            .exportUsed(format: "txt"),
            .exportFailed(format: "pdf", errorType: "disk_full"),
            .llmPromptResultUsed(provider: "openai"),
            .llmPromptResultFailed(provider: "openai", errorType: "auth"),
            .llmChatUsed(provider: "openai", source: .transcriptChat, messageCount: 3),
            .llmChatFailed(provider: "openai", source: .transcriptChat, errorType: "network"),
            .llmTransformUsed(provider: "openai"),
            .llmTransformFailed(provider: "openai", errorType: "network"),
            .transformExecuted(
                transformName: .polish,
                capturePath: .ax,
                replacePath: .clipboardPaste,
                llmMs: 1200,
                totalMs: 1500
            ),
            .transformFailed(transformName: .custom, reason: .replacementFailed),
            .transformOperation(
                operationID: "op-transform",
                outcome: .success,
                transformName: .polish,
                stage: .complete,
                capturePath: .ax,
                replacePath: .clipboardPaste,
                durationSeconds: 1.5,
                llmMs: 1200,
                totalMs: 1500,
                errorType: nil
            ),
            .askMenuOpened,
            .askPromptFired(source: .emptyState, group: "capture", label: "action_items"),
            .llmFormatterUsed(
                provider: "lmstudio",
                source: .dictation,
                durationSeconds: 1.2,
                inputChars: 480,
                outputChars: 512,
                defaultPromptUsed: true,
                inputTruncated: false
            ),
            .llmFormatterFailed(
                provider: "lmstudio",
                source: .transcription,
                durationSeconds: 0.4,
                errorType: "network",
                defaultPromptUsed: false,
                inputTruncated: true
            ),
            .llmProviderUnavailable(
                provider: "ollama",
                errorType: "LLMError.connectionFailed",
                feature: .formatter,
                source: .dictation
            ),
            .llmOperation(
                operationID: "op-llm",
                feature: "chat",
                provider: "openai",
                streaming: false,
                outcome: .success,
                durationSeconds: 1.2,
                inputChars: 480,
                outputChars: 512,
                inputTruncated: false,
                promptDefaultUsed: nil,
                messageCount: 3,
                errorType: nil
            ),
            .historySearched(resultCountBucket: "2_5"),
            .historyReplayed,
            .copyToClipboard(source: .transcription),
            .hotkeyCustomized(surface: .dictation, kind: .modifier),
            .processingModeChanged(mode: "precise"),
            .customWordAdded,
            .customWordDeleted,
            .snippetAdded,
            .snippetEdited,
            .snippetDeleted,
            .promptCreated,
            .promptUpdated,
            .promptDeleted,
            .settingChanged(setting: .saveHistory, value: "true"),
            .telemetryOptedOut,
            .onboardingCompleted(durationSeconds: 10.0),
            .licenseActivated,
            .trialStarted,
            .trialExpired,
            .purchaseStarted,
            .restoreAttempted,
            .restoreSucceeded,
            .restoreFailed(errorType: "storekit"),
            .permissionPrompted(permission: .microphone),
            .permissionGranted(permission: .microphone),
            .permissionDenied(permission: .accessibility),
            .modelLoaded(loadTimeSeconds: 2.5),
            .modelDownloadStarted(),
            .modelDownloadCompleted(durationSeconds: 30.0),
            .modelDownloadFailed(errorType: "network"),
            .modelOperation(
                operationID: "op-model",
                action: .warmUp,
                outcome: .success,
                stage: .warmUp,
                modelKind: .parakeetSTT,
                speechEngine: .parakeet,
                durationSeconds: 2.5,
                errorType: nil
            ),
            .speechEngineSwitchOperation(
                operationID: "op-switch",
                fromEngine: .parakeet,
                toEngine: .whisper,
                outcome: .success,
                durationSeconds: 1.1,
                blockedReason: nil,
                errorType: nil,
                wasCold: true
            ),
            .feedbackOperation(
                operationID: "op-feedback",
                category: "bug",
                outcome: .success,
                durationSeconds: 0.6,
                screenshotAttached: false,
                diagnosticLogAttached: false,
                systemInfoIncluded: true,
                errorType: nil
            ),
            .onboardingStep(
                step: "microphone",
                action: .forward,
                elapsedSeconds: 1.0,
                stepIndex: 2,
                totalSteps: 6,
                engineState: nil
            ),
            .licenseActivationFailed(errorType: "invalid_key"),
            .keystrokeSnippetFired(action: "return"),
            .meetingRecordingStarted(),
            .meetingRecordingCompleted(durationSeconds: 1800.0, liveWordCount: 4200, liveTranscriptLagged: false),
            .meetingRecordingCancelled(durationSeconds: 30.0),
            .meetingRecordingFailed(errorType: "tap_creation_failed"),
            .meetingOperation(
                operationID: "op-meeting",
                outcome: .success,
                trigger: .manual,
                durationSeconds: 1800.0,
                liveWordCount: 4200,
                liveTranscriptLagged: false,
                microphoneTrackPresent: true,
                systemTrackPresent: true,
                notesUsed: true,
                notesLengthBucket: "1_200",
                errorType: nil
            ),
            .meetingRecoveryDiscovered(count: 1, source: .launch, phases: [.recording]),
            .meetingRecoveryStarted(count: 1, source: .launch, phases: [.recording]),
            .meetingRecoveryCompleted(count: 1, durationSeconds: 4.2, source: .launch, phases: [.recording]),
            .meetingRecoveryDiscarded(count: 1, source: .settings, phases: [.recording]),
            .meetingRecoveryFailed(count: 1, source: .settings, phases: [.recording], errorType: "no_audio"),
            .meetingAutoStopProposed(reason: .meetingAppClosed),
            .meetingAutoStopConfirmed(reason: .meetingAppClosed),
            .meetingAutoStopVetoed(reason: .prolongedSilence),
            .micStallDetected(signature: .micMissing, elapsedMs: 3_000),
            .vadModelPrep(outcome: .prepared),
            .errorOccurred(domain: "STTError", code: "engineFailed", description: "test"),
            .crashOccurred(
                crashType: "signal", signal: "11", name: "SIGSEGV",
                crashTimestamp: "1711900000", crashAppVer: "0.5.1",
                crashOsVer: "15.3.1", uuid: "A1B2C3D4", slide: "0x100000",
                reason: nil, stackTrace: "0x1234\n0x5678"
            ),
            .cliOperation(
                operationID: "op-cli",
                command: "transcribe",
                subcommand: nil,
                outcome: .success,
                durationSeconds: 4.2,
                inputKind: .audio,
                outputFormat: "json",
                json: true,
                exitCode: 0,
                errorType: nil
            ),
            .autoSaveOperation(
                operationID: "op-auto-save",
                scope: .transcription,
                format: .md,
                outcome: .success,
                durationSeconds: 0.2,
                errorType: nil
            ),
        ]
    }

    private func eventuallyRecordedEvents(
        timeoutNanoseconds: UInt64 = 1_500_000_000,
        pollNanoseconds: UInt64 = 50_000_000
    ) async throws -> [RecordedTelemetryEvent] {
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < timeoutNanoseconds {
            let events = TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events)
            if !events.isEmpty {
                return events
            }
            try await Task.sleep(nanoseconds: pollNanoseconds)
        }
        return TelemetryMockURLProtocol.recordedPayloads().flatMap(\.events)
    }
}
