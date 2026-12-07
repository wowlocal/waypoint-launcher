import Foundation
import Observation

/// Coordinates the library's Play controls and in-flight native launches
/// across editions. The physical storage lock separately protects the files
/// across processes and other installations sharing the same Data folder.
@MainActor @Observable public final class WoWPlayGate {
    private var publications = 0
    @ObservationIgnored private var launches = 0
    @ObservationIgnored private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    public var isApplying: Bool { publications > 0 }

    public func launch(_ operation: () async throws -> Int32) async throws -> Int32 {
        guard !isApplying else { throw LaunchError.applyingWoWUpdate }
        launches += 1
        defer {
            launches -= 1
            if launches == 0 {
                for waiter in waiters.values { waiter.finish() }
                waiters.removeAll()
            }
        }
        return try await operation()
    }

    private func beginApplying() async throws {
        try Task.checkCancellation()
        publications += 1
        if launches > 0 {
            let id = UUID()
            let (events, continuation) = AsyncStream<Void>.makeStream()
            waiters[id] = continuation
            for await _ in events {}
            waiters[id] = nil
        }
        if Task.isCancelled {
            publications -= 1
            throw CancellationError()
        }
    }

    private func endApplying() { publications -= 1 }

    public nonisolated func whileApplying(_ operation: () async throws -> Void) async throws {
        try await beginApplying()
        do { try await operation() }
        catch { await endApplying(); throw error }
        await endApplying()
    }
}
