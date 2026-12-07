import Foundation
import os
import Testing
@testable import WaypointCore

/// Use real process exits without making fixture executables look like Battle.net
/// to the installer tests running alongside these.
@MainActor
private func sleeper() throws -> Process {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["90"]
    try child.run()
    return child
}

@MainActor
private func eventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
}

@Test @MainActor func battleNetExitWaitIncludesReplacementAgent() async throws {
    let app = try sleeper(), agent = try sleeper()
    defer { for child in [app, agent] where child.isRunning { child.terminate() } }
    let blockers = OSAllocatedUnfairLock(initialState: [app.processIdentifier, agent.processIdentifier])
    let registered = OSAllocatedUnfairLock(initialState: [pid_t]())
    let scans = OSAllocatedUnfairLock(initialState: 0)
    var completions = 0
    let wait = BattleNet.ExitWait(firstBlocker: {
        scans.withLock { $0 += 1 }
        return blockers.withLock { $0.first }
    }, stillBlocks: { pid in
        registered.withLock { $0.append(pid) }
        return blockers.withLock { $0.contains(pid) }
    }, whenClear: { completions += 1 })
    defer { wait.cancel() }

    try await eventually { registered.withLock { $0.last } == app.processIdentifier }
    blockers.withLock { $0.removeFirst() }
    app.terminate()
    try await eventually { registered.withLock { $0.last } == agent.processIdentifier }
    #expect(completions == 0)

    let replacement = try sleeper()
    defer { if replacement.isRunning { replacement.terminate() } }
    blockers.withLock { $0 = [replacement.processIdentifier] }
    agent.terminate()
    try await eventually { registered.withLock { $0.last } == replacement.processIdentifier }
    #expect(completions == 0)
    blockers.withLock { $0.removeAll() }
    replacement.terminate()
    try await eventually { completions == 1 }
    #expect(scans.withLock { $0 } == 4)
}

@Test @MainActor func battleNetExitWaitRechecksStalePIDAtRegistration() async throws {
    // The snapshot pointed to a blocker, but its PID now belongs to an
    // unrelated live process. Waiting for that process to quit could take days.
    let other = try sleeper()
    defer { if other.isRunning { other.terminate() } }
    let stale = other.processIdentifier
    let scans = OSAllocatedUnfairLock(initialState: 0)
    var completions = 0
    let wait = BattleNet.ExitWait(firstBlocker: {
        scans.withLock { count in
            count += 1
            return count == 1 ? stale : nil
        }
    }, stillBlocks: { _ in false }, whenClear: { completions += 1 })
    defer { wait.cancel() }
    try await eventually { completions == 1 }
    #expect(other.isRunning)
    #expect(scans.withLock { $0 } == 2)
}

@Test @MainActor func cancelledBattleNetWaitIgnoresLaterExit() async throws {
    let child = try sleeper()
    defer { if child.isRunning { child.terminate() } }
    let pid = child.processIdentifier
    let registered = OSAllocatedUnfairLock(initialState: false)
    let scans = OSAllocatedUnfairLock(initialState: 0)
    var called = false
    let wait = BattleNet.ExitWait(firstBlocker: {
        scans.withLock { $0 += 1 }
        return pid
    }, stillBlocks: { _ in
        registered.withLock { $0 = true }
        return true
    }, whenClear: { called = true })
    try await eventually { registered.withLock { $0 } }
    wait.cancel()
    child.terminate()
    try await eventually { !child.isRunning }
    #expect(!called)
    #expect(scans.withLock { $0 } == 1)
}

@Test @MainActor func battleNetExitWaitHandlesExecWithoutWaitingForTermination() async throws {
    let child = Process(), input = Pipe()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "read -r line && exec /bin/sleep 90"]
    child.standardInput = input
    try child.run()
    defer { if child.isRunning { child.terminate() } }
    let pid = child.processIdentifier
    let original = try #require(RunningProcesses.executablePath(of: pid))
    let registered = OSAllocatedUnfairLock(initialState: false)
    var called = false
    let wait = BattleNet.ExitWait(firstBlocker: {
        RunningProcesses.executablePath(of: pid) == original ? pid : nil
    }, stillBlocks: { pid in
        registered.withLock { $0 = true }
        return RunningProcesses.executablePath(of: pid) == original
    }, whenClear: { called = true })
    defer { wait.cancel() }
    try await eventually { registered.withLock { $0 } }
    try input.fileHandleForWriting.write(contentsOf: Data("\n".utf8))
    try await eventually { called }
    #expect(child.isRunning)
}
