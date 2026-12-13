import Darwin
import Foundation

/// Battle.net's own processes. Waypoint doesn't install or update games
/// while they run, so the two never write to the same game files at once
/// (the Agent patches games in the background). Simpler and sturdier than
/// sharing the Agent's locks.
public enum BattleNet {
    public enum Process: Sendable, Equatable {
        /// The Battle.net app (or one of its helpers).
        case app
        /// The background Agent that installs and patches games.
        case agent
    }

    /// Which Battle.net process an executable is, if any. The app lives
    /// wherever it was installed; the Agent in
    /// `/Users/Shared/Battle.net/Agent/Agent.<build>/Agent.app`.
    static func kind(ofExecutable path: String) -> Process? {
        if path.contains("/Battle.net.app/Contents/") { return .app }
        if path.contains("/Battle.net/Agent/"), path.hasSuffix("/Contents/MacOS/Agent") { return .agent }
        return nil
    }

    public static func running() -> Set<Process> {
        running(in: RunningProcesses.executables())
    }

    public static func running(in processes: [(pid: pid_t, path: String)]) -> Set<Process> {
        Set(processes.compactMap { kind(ofExecutable: $0.path) })
    }

    /// One live blocker is enough to defer a repair. On its exit, take a fresh
    /// snapshot so an Agent or helper started in the meantime is included.
    @MainActor
    public final class ExitWait {
        private let firstBlocker: @Sendable () -> pid_t?
        private let stillBlocks: @Sendable (pid_t) -> Bool
        private var whenClear: (() -> Void)?
        private var source: (any DispatchSourceProcess)?

        public convenience init(whenClear: @escaping () -> Void) {
            self.init(firstBlocker: {
                RunningProcesses.executables().first { BattleNet.kind(ofExecutable: $0.path) != nil }?.pid
            }, stillBlocks: { pid in
                RunningProcesses.executablePath(of: pid).flatMap(BattleNet.kind(ofExecutable:)) != nil
            }, whenClear: whenClear)
        }

        init(firstBlocker: @escaping @Sendable () -> pid_t?, stillBlocks: @escaping @Sendable (pid_t) -> Bool,
             whenClear: @escaping () -> Void) {
            self.firstBlocker = firstBlocker
            self.stillBlocks = stillBlocks
            self.whenClear = whenClear
            recheck()
        }

        static func waitForBattleNet() async throws {
            try await wait(firstBlocker: { RunningProcesses.executables().first { BattleNet.kind(ofExecutable: $0.path) != nil }?.pid },
                           stillBlocks: { RunningProcesses.executablePath(of: $0).flatMap(BattleNet.kind(ofExecutable:)) != nil })
        }

        static func wait(firstBlocker: @escaping @Sendable () -> pid_t?, stillBlocks: @escaping @Sendable (pid_t) -> Bool) async throws {
            try Task.checkCancellation()
            let (events, continuation) = AsyncStream<Void>.makeStream()
            let observer = ExitWait(firstBlocker: firstBlocker, stillBlocks: stillBlocks) { continuation.finish() }
            defer { observer.cancel() }
            for await _ in events {}
            try Task.checkCancellation()
        }

        public func cancel() {
            whenClear = nil
            source?.cancel()
            source = nil
        }

        private func recheck() {
            source?.cancel()
            source = nil
            Task { [weak self, firstBlocker] in
                guard self?.whenClear != nil else { return }
                let pid = await Task.detached(priority: .utility, operation: firstBlocker).value
                guard let self, let whenClear else { return }
                guard let pid else {
                    cancel()
                    whenClear()
                    return
                }
                let watch = DispatchSource.makeProcessSource(identifier: pid, eventMask: [.exit, .exec], queue: .main)
                let changed: @Sendable () -> Void = { [weak self, weak watch] in
                    MainActor.assumeIsolated {
                        guard let self, let watch, self.source === watch else { return }
                        self.recheck()
                    }
                }
                // The original PID can exit or be reused between the snapshot
                // and registration. Check its executable once the watch is armed.
                watch.setRegistrationHandler { [stillBlocks] in
                    Task.detached(priority: .utility) {
                        if !stillBlocks(pid) { await MainActor.run { changed() } }
                    }
                }
                watch.setEventHandler(handler: changed)
                source = watch
                watch.activate()
            }
        }
    }

    /// Throws while Battle.net or its Agent is running.
    public static func ensureNotRunning() throws {
        let running = running()
        guard running.isEmpty else {
            Log.warning(.gameUpdate, "battlenet_running", nil, ["app": running.contains(.app), "agent": running.contains(.agent)])
            throw UpdateError.battleNetRunning(agentOnly: !running.contains(.app))
        }
    }
}
