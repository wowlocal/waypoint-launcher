import Foundation
import Testing
@testable import WaypointCore

/// Redacted Connection.log from the real Forever client (1.60.1.71309).
private func log308() throws -> String {
    let url = try #require(Bundle.module.url(forResource: "reconnect-308", withExtension: "txt", subdirectory: "Fixtures/WoWLogin"))
    return try String(contentsOf: url, encoding: .utf8)
}

private let launch = Date(timeIntervalSince1970: 1796632323.027)
private func detects(_ text: String, start: Date = launch, capture: Date = launch.addingTimeInterval(1)) -> Bool {
    WoWLoginAttempt.rejectedSSO(in: Data(text.utf8), started: start, captured: capture, timeZone: TimeZone(secondsFromGMT: 10800)!)
}

@Test func wowRequiresItsOwnInitialSSOChallengeAndCompleteFatal308() throws {
    let log = try log308()
    #expect(detects(log))
    #expect(!detects(log.replacingOccurrences(of: " (308)", with: " (1016)")))
    #expect(!detects(log.replacingOccurrences(of: "usedSSO=\"true\"", with: "usedSSO=\"false\"")))
    #expect(!detects(log.replacingOccurrences(of: "hasPayload=\"true\"", with: "hasPayload=\"false\"")))
    #expect(!detects(log.replacingOccurrences(of: "loginType=\"(enum)1\"", with: "loginType=\"(enum)2\"")))
    let fatal = try #require(log.range(of: "Fatal login error received result=\" (308)\""))
    #expect(!detects(String(log[..<fatal.upperBound])))
    #expect(!detects(log.replacingOccurrences(of: "11:32:17.286  [N][Connection] Fatal", with: "15:32:17.286  [N][Connection] Fatal")))
    #expect(!detects(log, start: launch.addingTimeInterval(10), capture: launch.addingTimeInterval(15)))
    #expect(!detects(log, capture: launch.addingTimeInterval(-30)))

    // A later manual retry in the login screen doesn't rehabilitate the launcher's ticket.
    let manual = "12/7 11:33:00.000  [N][Connection] Glue login started loginType=\"(enum)2\"\n"
    #expect(detects(log + manual))
    let retried = log.replacingOccurrences(of: "12/7 11:32:16.539  [N][Connection] Glue login state reset requested", with: manual)
    #expect(!detects(retried))
}

@Test func wowObservesTheLaunchedWriterAndChecksTheFlushedLogAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("waypoint-wow-login-\(UUID())")
    let logs = root.appendingPathComponent("Logs")
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = logs.appendingPathComponent("Connection.log")
    // Fixed filename and inode, pre-existing from a previous launch.
    try Data("old session\n".utf8).write(to: file)
    let suite = "WaypointTests.WoW.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let options = LaunchOptions(gameKey: "WoW", userName: "test", preferencesDomain: suite, notesDomain: suite)
    let token = try #require(LoginToken("EU-00000000000000000000000000000001-1"))
    let other = try #require(LoginToken("EU-00000000000000000000000000000002-2"))
    try options.write(token: token.value, region: .eu, locale: nil)

    let writer = Process(), input = Pipe()
    writer.executableURL = URL(fileURLWithPath: "/bin/sh")
    writer.arguments = ["-c", "exec 3>\"$1\"; /bin/cat >&3", "wow-log-test", file.path]
    writer.standardInput = input
    try writer.run()
    defer { if writer.isRunning { writer.terminate() } }
    let receipt = try #require(await WoWLoginAttempt.capture(pid: writer.processIdentifier, in: root, token: token,
                                                            region: .eu, usedCache: true, timeout: .seconds(5)))
    var state = WoWLoginState.load(from: defaults)
    state.attempts["wowf"] = receipt
    state.save(to: defaults)
    let resumed = try #require(WoWLoginState.load(from: defaults).attempts["wowf"])
    #expect(resumed == receipt)
    #expect(resumed.isRunning)
    let start = try #require(ProcessStart.date(of: writer.processIdentifier))
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = .current
    fmt.dateFormat = "M/d HH:mm:ss.SSS"
    let text = try log308().replacingOccurrences(of: #"12/7 11:\d\d:\d\d\.\d\d\d"#, with: fmt.string(from: start),
                                                 options: .regularExpression)
    try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
    try input.fileHandleForWriting.close()
    writer.waitUntilExit()
    #expect(!resumed.isRunning)
    #expect(resumed.rejectedToken(options: options) == token)
    try options.write(token: other.value, region: .eu, locale: nil)
    #expect(resumed.rejectedToken(options: options) == nil)
    try options.write(token: token.value, region: .us, locale: nil)
    #expect(resumed.rejectedToken(options: options) == nil)
    try options.write(token: token.value, region: .eu, locale: nil)
    try Data(text.utf8).write(to: file, options: .atomic) // Replacement with identical contents.
    #expect(resumed.rejectedToken(options: options) == nil)
}

@Test func wowReauthenticationIsScopedAndCanReauthorizeTheSameToken() throws {
    let suite = "WaypointTests.WoW.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let old = try #require(LoginToken("EU-00000000000000000000000000000001-1"))
    let fresh = try #require(LoginToken("EU-00000000000000000000000000000002-1"))
    let other = try #require(LoginToken("EU-00000000000000000000000000000002-2"))
    var state = WoWLoginState.load(from: defaults)
    state.recovery.reject(old, region: .eu, needsManualSignIn: false)
    state.save(to: defaults)
    state = WoWLoginState.load(from: defaults)
    #expect(state.recovery.nextPlay(cached: old, region: .eu) == .signIn(replacing: old))
    #expect(state.recovery.nextPlay(cached: old, region: .us) == .useCached(old))
    #expect(state.recovery.nextPlay(cached: other, region: .eu) == .useCached(other))
    #expect(HearthstoneLoginRecovery.load(from: defaults).nextPlay(cached: old, region: .eu) == .useCached(old))
    state.reauthenticated(old, region: .eu)
    #expect(state.recovery.nextPlay(cached: old, region: .eu) == .useCached(old))
    state.recovery.reject(old, region: .eu, needsManualSignIn: true)
    #expect(state.recovery.nextPlay(cached: old, region: .eu) == .signInAgain)
    state.savedReplacement(fresh)
    #expect(!state.recovery.hasRejection(owner: old.accountID, region: .eu))
}
