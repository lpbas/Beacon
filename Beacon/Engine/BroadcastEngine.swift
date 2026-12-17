import Foundation
import Observation
import Network
import OSLog

/// Per-service lifecycle state shown in the UI.
enum ServiceRunState: Equatable {
    case stopped
    case delaying(secondsRemaining: Int)
    case resolving
    /// The user wants this service running but it isn't yet. Another attempt is
    /// scheduled at `nextAttempt` (nil while waiting for the network to come up).
    case waiting(WaitReason, nextAttempt: Date?)
    case broadcasting(serviceType: String, host: String, port: UInt16)
    /// A permanent error that retrying cannot fix. The user taps play to retry.
    case failed(String)
}

/// Why a service that should be running is waiting.
enum WaitReason: Equatable {
    /// Launch startup is waiting for the network path to become satisfied.
    case network
    /// The service couldn't be resolved or registered yet, e.g. its container
    /// is still booting or mDNSResponder restarted.
    case service
    /// dns_sd returned `kDNSServiceErr_PolicyDenied`: Local Network access is off.
    case localNetworkDenied
}

/// Orchestrates resolve → register for whitelisted services, tracks per-service
/// state, and supports per-service and master start/stop plus auto-refresh.
///
/// A started service keeps retrying with backoff until it broadcasts or the user
/// stops it. At launch, no local network work happens until the start delay has
/// passed and the network path is satisfied.
@Observable
@MainActor
final class BroadcastEngine {
    /// Minimum delay before the first local network operation when launched at
    /// login. Right after boot, Local Network privacy can misbehave for apps that
    /// touch the network too early.
    static let minimumLoginStartDelay = 30

    /// Launches this soon after boot are treated like login launches, in case
    /// the login item Apple Event isn't delivered.
    private static let earlyBootUptime: TimeInterval = 300

    /// Backoff between start attempts, in seconds; the last value repeats forever.
    static let retryDelays = [15, 30, 60]

    /// How long launch startup waits for a satisfied network path before going
    /// ahead anyway (a LAN without a default route may never report satisfied).
    private static let networkWaitLimitSeconds = 60

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let resolver: ServiceResolving
    @ObservationIgnored private let makeRegistrar: () -> ServiceRegistering
    @ObservationIgnored private let sleeper: RetrySleeper

    /// Observed per-entry run state, keyed by entry id.
    private(set) var states: [WhitelistEntry.ID: ServiceRunState] = [:]

    /// Final advertised name per running entry. May differ from the requested
    /// name when mDNS auto-renames a re-broadcast (e.g. "Name (2)").
    private(set) var broadcastNames: [WhitelistEntry.ID: String] = [:]

    /// False from launch until the start delay has passed and the network is up.
    /// Discovery waits for this so nothing touches the local network at launch.
    private(set) var isLaunchSettled = true

    /// Entries the user wants running. Only `stop` (or a permanent error)
    /// removes an id, so transient failures keep retrying.
    @ObservationIgnored private var desiredRunning: Set<WhitelistEntry.ID> = []
    @ObservationIgnored private var active: [WhitelistEntry.ID: ActiveRegistration] = [:]
    @ObservationIgnored private var retries: [WhitelistEntry.ID: RetryInfo] = [:]
    @ObservationIgnored private var resolveTasks: [WhitelistEntry.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var resolveTaskGenerations: [WhitelistEntry.ID: Int] = [:]
    @ObservationIgnored private var startOnLaunchTask: Task<Void, Never>?
    @ObservationIgnored private var delayedStartupIDs: Set<WhitelistEntry.ID> = []
    @ObservationIgnored private var refreshTimer: Timer?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var lastPathStatus: NWPath.Status?

    private struct ActiveRegistration {
        let registrar: ServiceRegistering
        var type: String
        var port: UInt16     // network byte order
        var txt: Data
    }

    private struct RetryInfo {
        /// Index into `retryDelays`; reset by a network event.
        var backoffStep = 0
        /// Failed attempts since the last success, for logging.
        var failures = 0
        var reason: WaitReason?
    }

    private enum ResolveOutcome {
        case resolved(type: String, service: ResolvedService)
        case unresolved(policyDenied: Bool)
        case cancelled
    }

    private enum ResolvePurpose {
        case start
        case refresh

        var logPrefix: String {
            switch self {
            case .start: "Start"
            case .refresh: "Auto-refresh"
            }
        }
    }

    init(store: Store,
         resolver: ServiceResolving = DNSSDServiceResolver(),
         makeRegistrar: @escaping () -> ServiceRegistering = { ServiceRegistrar() },
         sleeper: RetrySleeper = TaskRetrySleeper(),
         monitorsNetwork: Bool = true) {
        self.store = store
        self.resolver = resolver
        self.makeRegistrar = makeRegistrar
        self.sleeper = sleeper
        if monitorsNetwork { startPathMonitor() }
        reconfigureAutoRefresh()
        BeaconLog.engine.notice("Broadcast engine initialized")
    }

    // MARK: - Queries

    func runState(for id: WhitelistEntry.ID) -> ServiceRunState { states[id] ?? .stopped }
    func isActive(_ id: WhitelistEntry.ID) -> Bool { desiredRunning.contains(id) }
    var isAnyActive: Bool { !desiredRunning.isEmpty }

    var broadcastingCount: Int {
        states.values.filter {
            if case .broadcasting = $0 { return true }
            return false
        }.count
    }

    /// Permanent failures only; waiting services are not errors.
    var errorCount: Int {
        states.values.filter {
            if case .failed = $0 { return true }
            return false
        }.count
    }

    var hasErrors: Bool { errorCount > 0 }

    var waitingCount: Int {
        states.values.filter {
            if case .waiting = $0 { return true }
            return false
        }.count
    }

    var isLocalNetworkDenied: Bool {
        states.values.contains {
            if case .waiting(.localNetworkDenied, _) = $0 { return true }
            return false
        }
    }

    var startupDelaySecondsRemaining: Int? {
        states.values.compactMap { state in
            if case .delaying(let seconds) = state { return seconds }
            return nil
        }
        .max()
    }

    /// Names Beacon is currently advertising, used to flag our own re-broadcasts
    /// in Discovery so they are not whitelisted by mistake.
    var broadcastedNames: Set<String> { Set(broadcastNames.values) }

    // MARK: - Start / stop

    func start(_ entry: WhitelistEntry) {
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Starting \(entry.instanceName, privacy: .private)")
        }
        delayedStartupIDs.remove(entry.id)
        desiredRunning.insert(entry.id)
        retries[entry.id] = nil
        setState(.resolving, for: entry.id)
        scheduleResolveTask(for: entry, purpose: .start)
    }

    func stop(_ id: WhitelistEntry.ID) {
        if BeaconLog.isVerboseEnabled {
            let name = store.entries.first { $0.id == id }?.instanceName ?? "unknown"
            BeaconLog.engine.info("Stopping \(name, privacy: .private)")
        }
        delayedStartupIDs.remove(id)
        desiredRunning.remove(id)
        retries[id] = nil
        cancelResolveTask(for: id)
        withdrawRegistration(for: id)
        setState(.stopped, for: id)
    }

    func toggle(_ entry: WhitelistEntry) {
        if isActive(entry.id) { stop(entry.id) } else { start(entry) }
    }

    func startAll() {
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Starting all enabled services")
        }
        let delayedIDs = delayedStartupIDs
        cancelStartOnLaunchDelay(clearStates: false)
        for entry in store.entries where entry.isEnabled && (!desiredRunning.contains(entry.id) || delayedIDs.contains(entry.id)) {
            start(entry)
        }
    }

    func stopAll() {
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Stopping all running services")
        }
        cancelStartOnLaunchDelay(clearStates: true)
        for id in Array(desiredRunning) { stop(id) }
    }

    /// Lets Discovery browse before launch startup has settled, at the user's request.
    func settleLaunchNow() {
        isLaunchSettled = true
    }

    /// Defer all local network work at launch until the start delay has passed
    /// and the network path is satisfied, then start enabled entries if
    /// "Start broadcasting on launch" is on.
    func scheduleStartOnLaunch(launchedAsLoginItem: Bool) {
        guard startOnLaunchTask == nil else { return }

        let autoStart = store.settings.startBroadcastingOnLaunch
        let configuredDelay = autoStart ? store.settings.startDelaySeconds : 0
        let isEarlyLaunch = launchedAsLoginItem || ProcessInfo.processInfo.systemUptime < Self.earlyBootUptime
        let delay = isEarlyLaunch ? max(configuredDelay, Self.minimumLoginStartDelay) : configuredDelay
        BeaconLog.engine.notice("Deferring local network activity for \(delay, privacy: .public) seconds after launch; login item: \(launchedAsLoginItem, privacy: .public), auto-start: \(autoStart, privacy: .public)")

        let delayedEntries = autoStart ? store.entries.filter(\.isEnabled) : []
        delayedStartupIDs = Set(delayedEntries.map(\.id))
        desiredRunning.formUnion(delayedStartupIDs)
        isLaunchSettled = false
        if delay > 0 { updateStartupDelayStates(secondsRemaining: delay) }

        startOnLaunchTask = Task { @MainActor [weak self] in
            var remaining = delay
            while remaining > 0 {
                self?.updateStartupDelayStates(secondsRemaining: remaining)
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                remaining -= 1
            }
            guard !Task.isCancelled, let self else { return }
            await self.waitForNetworkAtLaunch()
            guard !Task.isCancelled else { return }
            self.startOnLaunchTask = nil
            self.isLaunchSettled = true
            BeaconLog.engine.notice("Launch startup settled; local network activity allowed")
            guard self.store.settings.startBroadcastingOnLaunch else {
                self.cancelStartOnLaunchDelay(clearStates: true)
                return
            }
            self.startDelayedStartupEntries()
        }
    }

    private func waitForNetworkAtLaunch() async {
        var waited = 0
        while lastPathStatus != .satisfied, waited < Self.networkWaitLimitSeconds {
            if waited == 0 {
                BeaconLog.engine.notice("Waiting for the network before starting services")
                for id in delayedStartupIDs { setState(.waiting(.network, nextAttempt: nil), for: id) }
            }
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            waited += 1
        }
        if lastPathStatus != .satisfied {
            BeaconLog.engine.notice("Network still not satisfied after \(waited, privacy: .public) seconds; starting anyway")
        }
    }

    // MARK: - Resolve + register

    private func resolveAndRegister(_ entry: WhitelistEntry) async {
        guard !Task.isCancelled else { return }
        switch await resolveFirst(entry, purpose: .start) {
        case .cancelled:
            return
        case .unresolved(let policyDenied):
            guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return }
            scheduleRetry(entry, reason: policyDenied ? .localNetworkDenied : .service)
        case .resolved(let type, let resolved):
            guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return }
            applyRegistration(entry: entry, type: type, resolved: resolved)
        }
    }

    /// Withdraw any registration and try the start again after the next backoff
    /// delay. The intent to run (`desiredRunning`) is kept.
    private func scheduleRetry(_ entry: WhitelistEntry, reason: WaitReason) {
        let id = entry.id
        var info = retries[id] ?? RetryInfo()
        let delay = Self.retryDelays[min(info.backoffStep, Self.retryDelays.count - 1)]
        info.backoffStep += 1
        info.failures += 1
        let reasonChanged = info.reason != reason
        info.reason = reason
        retries[id] = info

        if reasonChanged {
            BeaconLog.engine.notice("\(entry.instanceName, privacy: .private) is waiting (\(String(describing: reason), privacy: .public)); retrying with backoff")
        } else if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Attempt \(info.failures, privacy: .public) for \(entry.instanceName, privacy: .private) failed; retrying in \(delay, privacy: .public) seconds")
        }

        withdrawRegistration(for: id)
        setState(.waiting(reason, nextAttempt: Date().addingTimeInterval(TimeInterval(delay))), for: id)
        // May be called from inside the current resolve task; replacing it is
        // safe because that task does nothing further once it returns.
        scheduleResolveTask(for: entry, purpose: .start, after: delay)
    }

    /// Mark a service permanently failed and drop the intent to run it, so its
    /// row shows a play control. Only for errors retrying cannot fix.
    private func handlePermanentFailure(_ message: String, for id: WhitelistEntry.ID) {
        let name = store.entries.first { $0.id == id }?.instanceName ?? "unknown"
        BeaconLog.engine.error("Broadcast failed for \(name, privacy: .private): \(message, privacy: .public)")
        desiredRunning.remove(id)
        retries[id] = nil
        cancelResolveTask(for: id)
        withdrawRegistration(for: id)
        setState(.failed(message), for: id)
    }

    /// Try each candidate service type in order (preferred first, then the
    /// selected groups) and return the first that resolves, mirroring the
    /// Python script's `extract_service_info`.
    private func resolveFirst(_ entry: WhitelistEntry, purpose: ResolvePurpose) async -> ResolveOutcome {
        var policyDenied = false
        for type in resolveOrder(for: entry) {
            guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return .cancelled }
            do {
                let resolved = try await resolver.resolve(name: entry.instanceName, type: type)
                guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return .cancelled }
                if BeaconLog.isVerboseEnabled {
                    BeaconLog.engine.info("\(purpose.logPrefix, privacy: .public) resolved \(entry.instanceName, privacy: .private) with service type \(type, privacy: .public)")
                }
                return .resolved(type: type, service: resolved)
            } catch is CancellationError {
                return .cancelled
            } catch {
                guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return .cancelled }
                if let error = error as? DNSSDError, error.code.isPolicyDenied {
                    policyDenied = true
                }
                if BeaconLog.isVerboseEnabled {
                    BeaconLog.engine.debug("\(purpose.logPrefix, privacy: .public) could not resolve \(entry.instanceName, privacy: .private) as \(type, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        return .unresolved(policyDenied: policyDenied)
    }

    private func resolveOrder(for entry: WhitelistEntry) -> [String] {
        var seen = Set<String>()
        var order: [String] = []
        if let preferred = entry.preferredServiceType { order.append(preferred); seen.insert(preferred) }
        for type in store.settings.resolveServiceTypes where seen.insert(type).inserted {
            order.append(type)
        }
        return order
    }

    private func applyRegistration(entry: WhitelistEntry, type: String, resolved: ResolvedService) {
        store.recordResolve(id: entry.id, host: resolved.hostTarget, port: resolved.displayPort, serviceType: type)
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Applying registration for \(entry.instanceName, privacy: .private) as \(type, privacy: .public) to \(resolved.hostTarget, privacy: .private):\(resolved.displayPort, privacy: .public)")
        }
        let registrar = active[entry.id]?.registrar ?? makeRegistrar()
        active[entry.id] = ActiveRegistration(registrar: registrar, type: type, port: resolved.port, txt: resolved.txtData)
        let host = ServiceType.trimmingTrailingDot(resolved.hostTarget)
        let displayPort = resolved.displayPort
        registrar.register(name: entry.instanceName, type: type, domain: "local", port: resolved.port, txt: resolved.txtData) { [weak self] state in
            guard let self, self.desiredRunning.contains(entry.id) else { return }
            switch state {
            case .registered(let finalName):
                self.broadcastNames[entry.id] = finalName
                if let info = self.retries.removeValue(forKey: entry.id), info.failures > 0 {
                    BeaconLog.engine.notice("\(entry.instanceName, privacy: .private) broadcasting after \(info.failures + 1, privacy: .public) attempts")
                } else if BeaconLog.isVerboseEnabled {
                    BeaconLog.engine.info("Broadcasting \(entry.instanceName, privacy: .private) as \(finalName, privacy: .private)")
                }
                self.setState(.broadcasting(serviceType: type, host: host, port: displayPort), for: entry.id)
            case .failed(let message, let code):
                if code.isPermanent {
                    self.handlePermanentFailure(message, for: entry.id)
                } else {
                    self.scheduleRetry(entry, reason: code.isPolicyDenied ? .localNetworkDenied : .service)
                }
            case .registering, .idle:
                break
            }
        }
    }

    private func withdrawRegistration(for id: WhitelistEntry.ID) {
        active[id]?.registrar.stop()
        active[id] = nil
        broadcastNames[id] = nil
    }

    // MARK: - Auto refresh

    func reconfigureAutoRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        let minutes = store.settings.autoRefreshMinutes
        guard minutes > 0 else {
            if BeaconLog.isVerboseEnabled {
                BeaconLog.engine.info("Auto-refresh disabled")
            }
            return
        }
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Auto-refresh configured for every \(minutes, privacy: .public) minute(s)")
        }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: Double(minutes) * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshRunning() }
        }
    }

    /// Re-resolve running services and re-register only if host/port/TXT changed
    /// (handles container restarts and address changes).
    func refreshRunning() {
        let runningIDs = desiredRunning.intersection(active.keys)
        guard !runningIDs.isEmpty else { return }
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Auto-refresh checking \(runningIDs.count, privacy: .public) registered service(s)")
        }
        for id in runningIDs {
            guard let entry = store.entries.first(where: { $0.id == id }) else { continue }
            guard resolveTasks[id] == nil else { continue }
            scheduleResolveTask(for: entry, purpose: .refresh)
        }
    }

    private func refresh(_ entry: WhitelistEntry) async {
        guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return }
        let type: String
        let resolved: ResolvedService
        switch await resolveFirst(entry, purpose: .refresh) {
        case .cancelled:
            return
        case .unresolved:
            guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return }
            if BeaconLog.isVerboseEnabled {
                BeaconLog.engine.debug("Auto-refresh could not resolve \(entry.instanceName, privacy: .private); keeping current registration")
            }
            return
        case .resolved(let resolvedType, let service):
            type = resolvedType
            resolved = service
        }
        guard !Task.isCancelled, desiredRunning.contains(entry.id) else { return }
        if let current = active[entry.id],
           current.type == type, current.port == resolved.port, current.txt == resolved.txtData {
            if BeaconLog.isVerboseEnabled {
                BeaconLog.engine.debug("Refresh found no changes for \(entry.instanceName, privacy: .private)")
            }
            return // unchanged
        }
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Refresh detected changes for \(entry.instanceName, privacy: .private)")
        }
        applyRegistration(entry: entry, type: type, resolved: resolved)
    }

    // MARK: - Network monitoring

    private func startPathMonitor() {
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.info("Starting network path monitor")
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor in self?.handlePathStatus(status) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "beacon.path"))
    }

    /// When the network comes back, refresh running services and retry waiting
    /// ones immediately with their backoff reset.
    func handlePathStatus(_ status: NWPath.Status) {
        if BeaconLog.isVerboseEnabled {
            BeaconLog.engine.debug("Network path status changed to \(String(describing: status), privacy: .public)")
        }
        let becameSatisfied = status == .satisfied && lastPathStatus != .satisfied && lastPathStatus != nil
        lastPathStatus = status
        guard becameSatisfied else { return }
        BeaconLog.engine.notice("Network became available; refreshing running services and retrying waiting ones")
        refreshRunning()
        retryWaitingNow()
    }

    private func retryWaitingNow() {
        for entry in store.entries where desiredRunning.contains(entry.id) {
            guard case .waiting(let reason, _) = states[entry.id], reason != .network else { continue }
            retries[entry.id]?.backoffStep = 0
            setState(.resolving, for: entry.id)
            scheduleResolveTask(for: entry, purpose: .start)
        }
    }

    // MARK: - Helpers

    private func scheduleResolveTask(for entry: WhitelistEntry, purpose: ResolvePurpose, after delay: Int = 0) {
        let id = entry.id
        resolveTasks[id]?.cancel()
        let generation = nextResolveTaskGeneration(for: id)
        let sleeper = self.sleeper
        resolveTasks[id] = Task { @MainActor [weak self] in
            if delay > 0 {
                do { try await sleeper.sleep(seconds: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.resolveTaskGenerations[id] == generation else { return }
            if delay > 0 {
                guard self.desiredRunning.contains(id) else { return }
                if BeaconLog.isVerboseEnabled {
                    BeaconLog.engine.info("Retrying \(entry.instanceName, privacy: .private)")
                }
                self.setState(.resolving, for: id)
            }
            switch purpose {
            case .start:
                await self.resolveAndRegister(entry)
            case .refresh:
                await self.refresh(entry)
            }
            if self.resolveTaskGenerations[id] == generation {
                self.resolveTasks[id] = nil
            }
        }
    }

    private func cancelResolveTask(for id: WhitelistEntry.ID) {
        resolveTasks[id]?.cancel()
        resolveTasks[id] = nil
        _ = nextResolveTaskGeneration(for: id)
    }

    private func nextResolveTaskGeneration(for id: WhitelistEntry.ID) -> Int {
        let generation = (resolveTaskGenerations[id] ?? 0) + 1
        resolveTaskGenerations[id] = generation
        return generation
    }

    private func setState(_ state: ServiceRunState, for id: WhitelistEntry.ID) {
        states[id] = state
    }

    private func updateStartupDelayStates(secondsRemaining: Int) {
        for id in Array(delayedStartupIDs) {
            guard desiredRunning.contains(id),
                  store.entries.contains(where: { $0.id == id && $0.isEnabled }) else {
                delayedStartupIDs.remove(id)
                continue
            }
            setState(.delaying(secondsRemaining: max(1, secondsRemaining)), for: id)
        }
    }

    private func startDelayedStartupEntries() {
        let ids = delayedStartupIDs
        delayedStartupIDs.removeAll()
        guard !ids.isEmpty else { return }

        for entry in store.entries where entry.isEnabled && ids.contains(entry.id) && desiredRunning.contains(entry.id) {
            setState(.resolving, for: entry.id)
            scheduleResolveTask(for: entry, purpose: .start)
        }
    }

    private func cancelStartOnLaunchDelay(clearStates: Bool) {
        startOnLaunchTask?.cancel()
        startOnLaunchTask = nil
        isLaunchSettled = true
        let ids = delayedStartupIDs
        delayedStartupIDs.removeAll()
        guard clearStates else { return }
        for id in ids {
            switch states[id] {
            case .delaying, .waiting(.network, _):
                desiredRunning.remove(id)
                setState(.stopped, for: id)
            default:
                break
            }
        }
    }
}
