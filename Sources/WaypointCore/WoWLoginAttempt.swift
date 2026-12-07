import Darwin
import Foundation

/// WoW buffers its flavor's Logs/Connection.log and may only flush the failure
/// on exit. Keep the identity of the file the launched client opened, never a
/// credential or log contents. The same receipt works after Waypoint restarts.
public struct WoWLoginAttempt: Codable, Equatable, Sendable {
    public let owner: String
    public let region: Region
    public let usedCache: Bool
    public let pid: pid_t
    private let processStart: Date
    private let captured: Date
    private let timeZone: TimeZone
    private let log: URL
    private let inode: ino_t
    private let device: dev_t
    private let fingerprint: Data

    func matches(_ token: LoginToken) -> Bool { GameLoginRecovery.fingerprint(token) == fingerprint }

    public var isRunning: Bool { ProcessStart.date(of: pid) == processStart && RunningProcesses.executablePath(of: pid) != nil }

    public static func capture(pid: pid_t, in flavor: URL, token: LoginToken, region: Region, usedCache: Bool,
                               timeout: Duration = .seconds(15)) async -> Self? {
        let url = flavor.appendingPathComponent("Logs/Connection.log")
        guard let started = ProcessStart.date(of: pid) else { return nil }
        let deadline = ContinuousClock.now + timeout
        repeat {
            guard !Task.isCancelled, ProcessStart.date(of: pid) == started else { return nil }
            if let path = RunningProcesses.kernelPath(of: url),
               let handle = ProcessLog.openWriter(pid: pid, matching: { $0 == path && $1.vst_mode & S_IFMT == S_IFREG }) {
                defer { try? handle.close() }
                var file = stat()
                guard fstat(handle.fileDescriptor, &file) == 0 else { return nil }
                return Self(owner: token.accountID, region: region, usedCache: usedCache, pid: pid, processStart: started, captured: Date(),
                            timeZone: .current, log: URL(fileURLWithPath: path), inode: file.st_ino, device: file.st_dev,
                            fingerprint: GameLoginRecovery.fingerprint(token))
            }
            guard (try? await Task.sleep(for: .milliseconds(500))) != nil else { return nil }
        } while ContinuousClock.now < deadline
        return nil
    }

    public func rejectedToken(options: LaunchOptions) -> LoginToken? {
        let fd = open(log.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var file = stat()
        let limit = 256 * 1024
        guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
              file.st_ino == inode, file.st_dev == device,
              let data = try? handle.read(upToCount: limit),
              Self.rejectedSSO(in: data, started: processStart, captured: captured, timeZone: timeZone),
              let stored = try? options.storedToken(), let token = LoginToken(stored),
              matches(token), options.matchesHandoff(token: token, region: region)
        else { return nil }
        return token
    }

    static func rejectedSSO(in data: Data, started: Date, captured: Date, timeZone: TimeZone) -> Bool {
        guard let newline = data.lastIndex(of: 10) else { return false }
        let lines = String(decoding: data[...newline], as: UTF8.self).split(whereSeparator: \.isNewline)
        let separator = "  [N][Connection] "
        guard let header = lines.first, let split = header.range(of: separator),
              header[split.upperBound...] == "Client connection initialized" else { return false }
        // The fixed filename can be truncated and reused with the same inode.
        // Match this session header, including across midnight on New Year's Eve.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy M/d HH:mm:ss.SSS"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard captured >= started, captured.timeIntervalSince(started) < 120 else { return false }
        let earliest = started.addingTimeInterval(-0.002)
        func inWindow(_ stamp: Substring, until end: Date) -> Bool {
            let years = Set([calendar.component(.year, from: earliest), calendar.component(.year, from: end)])
            return years.contains { year in
                formatter.date(from: "\(year) \(stamp)").map { $0 >= earliest && $0 <= end } == true
            }
        }
        guard inWindow(header[..<split.lowerBound], until: captured.addingTimeInterval(1)) else { return false }

        var launcherLogin = false, challenged = false
        for line in lines.dropFirst() {
            guard let split = line.range(of: separator) else { continue }
            let message = line[split.upperBound...]
            if message == "Client connection initialized" { return false }
            if message.hasPrefix("Glue login started ") {
                guard !launcherLogin, message.hasPrefix("Glue login started loginType=\"(enum)1\" ") else { return false }
                launcherLogin = true
            } else if launcherLogin && message.hasSuffix(" external challenge received usedSSO=\"true\" hasPayload=\"true\"") {
                challenged = true
            } else if message.hasPrefix("Fatal login error received result=\"") {
                return challenged && message.hasSuffix(" (308)\"")
                    && inWindow(line[..<split.lowerBound], until: started.addingTimeInterval(300))
            } else if message.hasSuffix(" login session destroy requested isInitialized=\"true\"") {
                return false
            }
        }
        return false
    }
}

public struct WoWLoginState: Codable, Equatable, Sendable {
    public var attempts: [String: WoWLoginAttempt] = [:]
    public var recovery = GameLoginRecovery()

    private static let key = "verifiedWoWLoginRecovery"

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), let state = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        return state
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    public mutating func savedReplacement(_ token: LoginToken) {
        attempts = attempts.filter { $0.value.owner != token.accountID || $0.value.matches(token) }
        recovery.savedReplacement(token)
    }

    public mutating func reauthenticated(_ token: LoginToken, region: Region) {
        // An interactive login can reauthorize even the same ticket string.
        attempts = attempts.filter { $0.value.owner != token.accountID || $0.value.region != region }
        recovery.clear(for: token, region: region)
    }

    public mutating func remove(owner: String) {
        attempts = attempts.filter { $0.value.owner != owner }
        recovery.remove(owner: owner)
    }
}
