import XCTest
import dnssd

@MainActor
final class BroadcastEngineTests: XCTestCase {
    private var directory: URL!
    private var store: Store!
    private var resolver: FakeResolver!
    private var registrars: FakeRegistrarFactory!
    private var sleeper: ManualSleeper!
    private var engine: BroadcastEngine!
    private var entry: WhitelistEntry!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BeaconTests-\(UUID().uuidString)", isDirectory: true)
        store = Store(directory: directory)
        // Only the preferred type is tried, so one resolve call is one attempt.
        store.settings.selectedGroupIDs = []
        store.settings.extraServiceTypes = []
        entry = store.addEntry(instanceName: "Beacon Retry Test", preferredServiceType: "_hap._tcp")
        resolver = FakeResolver()
        registrars = FakeRegistrarFactory()
        sleeper = ManualSleeper()
        engine = BroadcastEngine(store: store,
                                 resolver: resolver,
                                 makeRegistrar: { [registrars] in registrars!.make() },
                                 sleeper: sleeper,
                                 monitorsNetwork: false)
    }

    override func tearDown() async throws {
        engine.stopAll()
        try? FileManager.default.removeItem(at: directory)
    }

    func testFailFailSucceedBroadcastsWithBackoff() async {
        resolver.failuresBeforeSuccess = 2
        engine.start(entry)

        await waitUntil { self.sleeper.pendingCount == 1 }
        XCTAssertEqual(sleeper.requested, [15])
        assertWaiting(.service)
        XCTAssertTrue(engine.isActive(entry.id))
        XCTAssertFalse(engine.hasErrors, "Waiting services are not errors")

        sleeper.fireAll()
        await waitUntil { self.sleeper.pendingCount == 1 && self.resolver.calls == 2 }
        XCTAssertEqual(sleeper.requested, [15, 30])

        sleeper.fireAll()
        await waitUntil { self.engine.broadcastingCount == 1 }
        XCTAssertEqual(resolver.calls, 3)
        XCTAssertEqual(registrars.registrations, 1)
        XCTAssertEqual(sleeper.requested, [15, 30])
    }

    func testBackoffCapsAtSixtySeconds() async {
        resolver.failuresBeforeSuccess = .max
        engine.start(entry)
        for attempt in 1...4 {
            await waitUntil { self.sleeper.pendingCount == 1 && self.resolver.calls == attempt }
            sleeper.fireAll()
        }
        await waitUntil { self.sleeper.pendingCount == 1 && self.resolver.calls == 5 }
        XCTAssertEqual(sleeper.requested, [15, 30, 60, 60, 60])
    }

    func testStopDuringPendingRetryNeverRegisters() async {
        resolver.failuresBeforeSuccess = 1
        engine.start(entry)
        await waitUntil { self.sleeper.pendingCount == 1 }

        engine.stop(entry.id)
        await waitUntil { self.sleeper.pendingCount == 0 }
        sleeper.fireAll()
        await settle()

        XCTAssertEqual(resolver.calls, 1)
        XCTAssertEqual(registrars.registrations, 0)
        XCTAssertEqual(engine.runState(for: entry.id), .stopped)
        XCTAssertFalse(engine.isActive(entry.id))
    }

    func testStopWhileRegisteringIgnoresLateCallback() async {
        registrars.deliversAutomatically = false
        engine.start(entry)
        await waitUntil { self.registrars.registrations == 1 }

        engine.stop(entry.id)
        registrars.deliverPending(.registered(name: "Beacon Retry Test"))
        await settle()

        XCTAssertEqual(engine.runState(for: entry.id), .stopped)
        XCTAssertEqual(engine.broadcastingCount, 0)
    }

    func testNetworkEventRetriesImmediatelyAndResetsBackoff() async {
        resolver.failuresBeforeSuccess = 3
        engine.start(entry)
        await waitUntil { self.sleeper.pendingCount == 1 }
        sleeper.fireAll()
        await waitUntil { self.sleeper.pendingCount == 1 && self.resolver.calls == 2 }
        XCTAssertEqual(sleeper.requested, [15, 30])

        engine.handlePathStatus(.unsatisfied)
        engine.handlePathStatus(.satisfied)
        await waitUntil { self.resolver.calls == 3 && self.sleeper.pendingCount == 1 }
        XCTAssertEqual(sleeper.requested, [15, 30, 15], "Network event resets the backoff")

        engine.handlePathStatus(.unsatisfied)
        engine.handlePathStatus(.satisfied)
        await waitUntil { self.engine.broadcastingCount == 1 }
        XCTAssertEqual(resolver.calls, 4)
        XCTAssertEqual(sleeper.requested, [15, 30, 15])
    }

    func testRegisterFailureRetriesAndReleasesRegistrar() async {
        registrars.outcomes = [.failed("Register reply: mDNSResponder not running",
                                       code: DNSServiceErrorType(kDNSServiceErr_ServiceNotRunning))]
        engine.start(entry)
        await waitUntil { self.sleeper.pendingCount == 1 }
        assertWaiting(.service)
        XCTAssertEqual(registrars.stops, 1, "Failed registration releases its ref")
        XCTAssertEqual(sleeper.requested, [15])

        sleeper.fireAll()
        await waitUntil { self.engine.broadcastingCount == 1 }
        XCTAssertEqual(registrars.registrations, 2)

        // Success resets the backoff: a later failure starts again at 15 s.
        registrars.outcomes = [.failed("Register reply: Connection to mDNSResponder lost",
                                       code: DNSServiceErrorType(kDNSServiceErr_DefunctConnection))]
        registrars.redeliverToLast()
        await waitUntil { self.sleeper.pendingCount == 1 }
        XCTAssertEqual(sleeper.requested, [15, 15])
    }

    func testPolicyDeniedShowsLocalNetworkStateAndKeepsRetrying() async {
        resolver.error = DNSSDError(code: DNSServiceErrorType(kDNSServiceErr_PolicyDenied), context: "Resolve reply")
        resolver.failuresBeforeSuccess = 1
        engine.start(entry)
        await waitUntil { self.sleeper.pendingCount == 1 }
        assertWaiting(.localNetworkDenied)
        XCTAssertTrue(engine.isLocalNetworkDenied)

        sleeper.fireAll()
        await waitUntil { self.engine.broadcastingCount == 1 }
        XCTAssertFalse(engine.isLocalNetworkDenied)
    }

    func testTimeoutIsNotTreatedAsPolicyDenied() async {
        resolver.failuresBeforeSuccess = 1
        engine.start(entry)
        await waitUntil { self.sleeper.pendingCount == 1 }
        assertWaiting(.service)
        XCTAssertFalse(engine.isLocalNetworkDenied)
    }

    func testPermanentRegisterErrorFails() async {
        registrars.outcomes = [.failed("Register reply: Bad parameter",
                                       code: DNSServiceErrorType(kDNSServiceErr_BadParam))]
        engine.start(entry)
        await waitUntil { self.engine.hasErrors }
        XCTAssertFalse(engine.isActive(entry.id))
        XCTAssertEqual(sleeper.requested, [])
    }

    // MARK: - Helpers

    private func assertWaiting(_ reason: WaitReason, file: StaticString = #filePath, line: UInt = #line) {
        guard case .waiting(let actual, let next) = engine.runState(for: entry.id) else {
            return XCTFail("Expected waiting, got \(engine.runState(for: entry.id))", file: file, line: line)
        }
        XCTAssertEqual(actual, reason, file: file, line: line)
        XCTAssertNotNil(next, file: file, line: line)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for condition", file: file, line: line)
    }

    /// Give any stray tasks a chance to run.
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

// MARK: - Fakes

private final class FakeResolver: ServiceResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var failuresBeforeSuccess = 0
    var error: Error = DNSSDError(code: DNSServiceErrorType(kDNSServiceErr_Timeout), context: "Resolve")

    var calls: Int { lock.withLock { _calls } }

    func resolve(name: String, type: String) async throws -> ResolvedService {
        let call = lock.withLock { _calls += 1; return _calls }
        if call <= failuresBeforeSuccess { throw error }
        return ResolvedService(fullName: "\(name).\(type).local.",
                               hostTarget: "container.local.",
                               port: UInt16(51999).bigEndian,
                               txtData: Data([3, 0x61, 0x3D, 0x62]),
                               interfaceIndex: 0)
    }
}

@MainActor
private final class FakeRegistrarFactory {
    /// Scripted outcomes for successive registrations; `.registered` when empty.
    var outcomes: [ServiceRegistrar.State] = []
    var deliversAutomatically = true
    private(set) var registrations = 0
    private(set) var stops = 0
    private var last: FakeRegistrar?

    func make() -> ServiceRegistering {
        FakeRegistrar(factory: self)
    }

    fileprivate func didRegister(_ registrar: FakeRegistrar, name: String) {
        registrations += 1
        last = registrar
        guard deliversAutomatically else { return }
        let outcome = outcomes.isEmpty ? .registered(name: name) : outcomes.removeFirst()
        DispatchQueue.main.async { registrar.deliver(outcome) }
    }

    fileprivate func didStop() { stops += 1 }

    func deliverPending(_ state: ServiceRegistrar.State) {
        last?.deliver(state)
    }

    /// Simulate a later callback on the current registration (e.g. a failure
    /// after mDNSResponder restarts).
    func redeliverToLast() {
        guard let last, !outcomes.isEmpty else { return }
        last.deliver(outcomes.removeFirst())
    }
}

@MainActor
private final class FakeRegistrar: ServiceRegistering {
    private let factory: FakeRegistrarFactory
    private var onState: ((ServiceRegistrar.State) -> Void)?

    init(factory: FakeRegistrarFactory) { self.factory = factory }

    nonisolated func register(name: String, type: String, domain: String, port: UInt16, txt: Data,
                              onState: @escaping (ServiceRegistrar.State) -> Void) {
        MainActor.assumeIsolated {
            self.onState = onState
            factory.didRegister(self, name: name)
        }
    }

    nonisolated func stop() {
        MainActor.assumeIsolated {
            guard onState != nil else { return }
            onState = nil
            factory.didStop()
        }
    }

    func deliver(_ state: ServiceRegistrar.State) {
        onState?(state)
    }
}

/// A sleeper the test releases by hand. Records every requested delay and
/// honours task cancellation like `Task.sleep`.
private final class ManualSleeper: RetrySleeper, @unchecked Sendable {
    private let lock = NSLock()
    private var _requested: [Int] = []
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]

    var requested: [Int] { lock.withLock { _requested } }
    var pendingCount: Int { lock.withLock { pending.count } }

    func sleep(seconds: Int) async throws {
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.withLock {
                    _requested.append(seconds)
                    pending[token] = continuation
                }
                if Task.isCancelled { cancel(token) }
            }
        } onCancel: {
            cancel(token)
        }
    }

    func fireAll() {
        let continuations = lock.withLock {
            let values = Array(pending.values)
            pending.removeAll()
            return values
        }
        continuations.forEach { $0.resume() }
    }

    private func cancel(_ token: UUID) {
        let continuation = lock.withLock { pending.removeValue(forKey: token) }
        continuation?.resume(throwing: CancellationError())
    }
}
