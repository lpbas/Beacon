import Foundation

/// Resolves a service instance. Abstracted so `BroadcastEngine` can be tested
/// without real mDNS.
protocol ServiceResolving {
    func resolve(name: String, type: String) async throws -> ResolvedService
}

/// Holds one registration alive until `stop()`. `ServiceRegistrar` is the real
/// implementation; tests substitute a fake.
protocol ServiceRegistering: AnyObject {
    /// - Parameter port: in **network byte order**.
    func register(name: String,
                  type: String,
                  domain: String,
                  port: UInt16,
                  txt: Data,
                  onState: @escaping (ServiceRegistrar.State) -> Void)
    func stop()
}

/// Waits between retry attempts. Must throw `CancellationError` when the
/// calling task is cancelled, so a stopped service never retries.
protocol RetrySleeper: Sendable {
    func sleep(seconds: Int) async throws
}

struct DNSSDServiceResolver: ServiceResolving {
    func resolve(name: String, type: String) async throws -> ResolvedService {
        try await ServiceResolver.resolve(name: name, type: type)
    }
}

extension ServiceRegistrar: ServiceRegistering {}

struct TaskRetrySleeper: RetrySleeper {
    func sleep(seconds: Int) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }
}
