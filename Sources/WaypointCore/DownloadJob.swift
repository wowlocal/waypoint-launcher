import Foundation
import Observation

/// Owns one install/update task. Pausing cancels network requests and waits
/// for the installer to unwind before allowing another writer to start.
/// The operation retains its options and reuses staged/journaled data on run.
@MainActor
@Observable
public final class DownloadJob {
    public enum State: Equatable, Sendable {
        case ready, running, pausing, paused, completed
        case failed(String)
    }

    public typealias Progress = @Sendable (UpdateProgress) -> Void
    public typealias Operation = @Sendable (@escaping Progress) async throws -> Void

    public private(set) var state: State = .ready {
        didSet { updateSleepPrevention() }
    }
    public private(set) var progress: UpdateProgress?
    /// Opt-in for this job. Pausing releases the hold; resuming restores it.
    public var keepsMacAwake = false {
        didSet {
            updateSleepPrevention()
            checkpointIfNeeded(force: true)
        }
    }
    public var request: DownloadRequest? { checkpoint?.record.request }
    public var isAutomaticUpdate: Bool {
        guard let record = checkpoint?.record else { return false }
        return record.automaticUpdate == true && record.request.kind == .update && record.failure == nil
    }
    /// A scheduled update the person paused or resumed themselves. Until it
    /// finishes or is cancelled, no other automatic update starts.
    public var isTakenOverFromSchedule: Bool {
        guard let record = checkpoint?.record else { return false }
        return record.automaticUpdate == false && record.request.kind == .update && record.failure == nil
    }
    public var continuesDuringGameplay: Bool {
        checkpoint?.record.continuesDuringGameplay == true && request?.canStageDuringGameplay == true
    }
    public private(set) var pendingGameplayRestore = false
    public var canPause: Bool { state == .running }
    public var canResume: Bool {
        switch state {
        case .paused, .failed: task == nil
        default: false
        }
    }
    public var canCancel: Bool { canResume }

    /// Recent network throughput, excluding data reused from an earlier run.
    /// Read on demand so tooltips remain accurate during a network stall.
    public var bytesPerSecond: Double? { state == .running ? speed?.bytesPerSecond() : nil }

    @ObservationIgnored private let uid: String
    @ObservationIgnored private let category: Diagnostics.Category
    @ObservationIgnored private let operation: Operation
    @ObservationIgnored private var task: Task<State, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var speed: DownloadSpeed?
    @ObservationIgnored private var sleepPrevention: DownloadSleepPrevention?
    @ObservationIgnored private var checkpoint: DownloadCheckpoint?

    public init(uid: String, category: Diagnostics.Category, operation: @escaping Operation) {
        self.uid = uid
        self.category = category
        self.operation = operation
    }

    convenience init(checkpoint: DownloadCheckpoint, restoring: Bool, operation: @escaping Operation) {
        let record = checkpoint.record
        self.init(uid: record.request.key, category: record.request.category, operation: operation)
        progress = record.progress
        keepsMacAwake = record.keepsMacAwake
        state = restoring ? .paused : .ready
        self.checkpoint = checkpoint
        pendingGameplayRestore = restoring && continuesDuringGameplay && record.failure == nil
    }

    /// A second caller cannot start a duplicate task, including while pausing.
    @discardableResult
    public func run() async -> State {
        guard state == .ready || canResume else { return state }
        pendingGameplayRestore = false
        generation = UUID()
        let generation = generation
        let speed = DownloadSpeed()
        self.speed = speed
        // Checking starts over: the row goes back to waiting, not to where it was.
        if progress?.isChecking == true || progress?.isWaiting == true { progress = nil }
        state = .running
        do { try saveCheckpoint() }
        catch {
            state = .failed("Could not save download state: \(errorMessage(error))")
            checkpoint?.record.automaticUpdate = nil
            return state
        }
        let task = Task { [self] () -> State in
            let result: State
            do {
                try Task.checkCancellation()
                let report: Progress = { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.generation == generation, self.state == .running || self.state == .pausing else { return }
                        let wasWaiting = self.progress?.isWaiting == true
                        self.progress = value
                        if wasWaiting != value.isWaiting { self.updateSleepPrevention() }
                        if !value.isChecking { self.checkpointIfNeeded(force: false) }
                    }
                }
                try await WoWStorageUpdate.$allowsWaiting.withValue(continuesDuringGameplay) {
                    try await DownloadSpeed.$current.withValue(speed) { try await operation(report) }
                }
                // Finishing an already-started commit wins over a late pause.
                result = .completed
            } catch {
                if case UpdateError.gameRunning = error, let request,
                   GameCatalog.family(for: request.install.productCode) == .worldOfWarcraft {
                    if isAutomaticUpdate { checkpoint?.record.automaticUpdate = false }
                    result = .paused
                    Log.notice(category, "paused_for_game", nil, ["uid": uid])
                } else if Task.isCancelled, state == .pausing, NetworkRetry.isCancellation(error) {
                    result = .paused
                    Log.notice(category, "paused", nil, ["uid": uid])
                } else {
                    result = .failed(errorMessage(error))
                    Log.error(category, "failed", nil, ["uid": uid, "error": error])
                }
            }
            self.task = nil
            if result == .paused, progress?.isWaiting == true { progress = checkpoint?.record.progress }
            state = result
            if case .failed = result { checkpoint?.record.automaticUpdate = nil }
            do {
                if result == .completed { try discardCheckpoint() }
                else { try saveCheckpoint() }
            } catch {
                state = .failed("Could not save download state: \(errorMessage(error))")
                checkpoint?.record.automaticUpdate = nil
                Log.error(category, "checkpoint_failed", nil, ["uid": uid, "error": error])
            }
            return state
        }
        self.task = task
        return await task.value
    }

    public func pause() {
        guard canPause, let task else { return }
        state = .pausing
        Log.info(category, "pause_requested", nil, ["uid": uid])
        task.cancel()
    }

    /// Gameplay takes scheduled work out of the scheduler until the person
    /// resumes it. A checkpoint write failure must still stop the transfer.
    public func pauseForGameplay() {
        guard !continuesDuringGameplay, canPause else { return }
        if isAutomaticUpdate, let checkpoint {
            checkpoint.record.automaticUpdate = false
            checkpointIfNeeded(force: true)
        }
        pause()
    }

    public func enableGameplayContinuation(updating request: DownloadRequest? = nil) -> Bool {
        guard let checkpoint, self.request?.canStageDuringGameplay == true, canResume else { return false }
        pendingGameplayRestore = false
        let prior = checkpoint.record
        if let request {
            guard request.canStageDuringGameplay, request.install.isSameInstallation(as: prior.request.install) else { return false }
            checkpoint.record.request = request
        }
        checkpoint.record.continuesDuringGameplay = true
        if checkpoint.record.automaticUpdate == true { checkpoint.record.automaticUpdate = false }
        state = .paused
        do {
            try saveCheckpoint()
            return true
        }
        catch {
            checkpoint.record = prior
            state = .failed("Could not save download state: \(errorMessage(error))")
            return false
        }
    }

    /// Quit preserves the explicit Resume; the person's Pause revokes it.
    public func pauseByPerson() {
        pendingGameplayRestore = false
        checkpoint?.record.continuesDuringGameplay = nil
        pause()
        checkpointIfNeeded(force: true)
    }

    public func waitUntilStopped() async { if let task { _ = await task.value } }

    /// A user's Pause or Resume takes precedence over the schedule, including
    /// after a restart. Commit that choice before changing the running task.
    /// `byPerson`: they paused or resumed it, so other automatic updates wait
    /// for this one; otherwise (automatic updates turned off for the game) it
    /// simply becomes an ordinary download, which also ends such a wait.
    public func makeManual(byPerson: Bool) throws {
        guard let checkpoint, let automatic = checkpoint.record.automaticUpdate,
              automatic || !byPerson else { return }
        let previous = checkpoint.record
        checkpoint.record.automaticUpdate = byPerson ? false : nil
        do { try saveCheckpoint() }
        catch {
            checkpoint.record = previous
            throw error
        }
    }

    public func saveCheckpoint() throws {
        try checkpoint?.save(progress: savedProgress, keepsMacAwake: keepsMacAwake,
                             failure: failureMessage, force: true)
    }

    func discardCheckpoint() throws {
        guard task == nil else { throw DownloadStoreError.inUse }
        try checkpoint?.remove()
        checkpoint = nil
    }

    /// What a resumed download starts from: checking files isn't progress
    /// it keeps (verifying begins again), so only downloading is saved.
    private var savedProgress: UpdateProgress? {
        guard let value = progress, !value.isChecking else { return nil }
        // Older versions can still restore this job. Applying counts local
        // copies, so never serialize that transient stage as download progress.
        if value.stage == .applying || value.isWaiting { return checkpoint?.record.progress }
        return value
    }

    private var failureMessage: String? {
        if case .failed(let message) = state { return message }
        return nil
    }

    private func checkpointIfNeeded(force: Bool) {
        do {
            try checkpoint?.save(progress: savedProgress, keepsMacAwake: keepsMacAwake,
                                 failure: failureMessage, force: force)
        } catch {
            Log.error(category, "checkpoint_failed", nil, ["uid": uid, "error": error])
        }
    }

    private func updateSleepPrevention() {
        if keepsMacAwake && progress?.isWaiting != true && (state == .running || state == .pausing) {
            if sleepPrevention == nil { sleepPrevention = DownloadSleepPrevention(uid: uid) }
        } else {
            sleepPrevention = nil
        }
    }
}
