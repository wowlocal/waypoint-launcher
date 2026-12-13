import Darwin
import Foundation

/// The client writes a per-launch Login.log. Process creation alone says
/// nothing about whether the game accepted the handoff.
public enum HearthstoneLogin {
    public enum Outcome: String, Sendable {
        case signedIn = "signed_in"
        case challengeExhausted = "challenge_exhausted"
    }

    public struct Observation: Sendable {
        public let outcome: Outcome?
        public let handoffMatches: Bool?
        public let otherLauncher: Bool?

        var isAttributable: Bool {
            handoffMatches == true && otherLauncher == false
        }

        public var permitsRecovery: Bool {
            outcome == .challengeExhausted && isAttributable
        }
    }

    public static func check(pid: pid_t, in root: URL, launchedAt: Date, options: LaunchOptions,
                             token: LoginToken, region: Region, timeout: Duration = .seconds(15),
                             otherLauncherAtHandoff: Bool,
                             hasOtherLauncher: @Sendable () -> Bool) async -> Observation {
        let (outcome, otherLauncher) = await observe(pid: pid, in: root, launchedAt: launchedAt, timeout: timeout,
                                                   otherLauncherAtHandoff: otherLauncherAtHandoff,
                                                   hasOtherLauncher: hasOtherLauncher)
        guard let outcome else {
            return Observation(outcome: nil, handoffMatches: nil, otherLauncher: nil)
        }
        return Observation(outcome: outcome, handoffMatches: options.matchesHandoff(token: token, region: region),
                           otherLauncher: otherLauncher || hasOtherLauncher())
    }

    /// Bounded and off the main actor. A missing or unfamiliar log is inconclusive.
    static func observe(pid: pid_t, in root: URL, launchedAt: Date, timeout: Duration = .seconds(15),
                        otherLauncherAtHandoff: Bool = false,
                        hasOtherLauncher: @Sendable () -> Bool = { false }) async -> (Outcome?, Bool) {
        let logs = root.appendingPathComponent("Logs").resolvingSymlinksInPath()
        let deadline = ContinuousClock.now + timeout
        var nextLauncherCheck = ContinuousClock.now
        var otherLauncher = otherLauncherAtHandoff
        var log: FileHandle?
        defer { try? log?.close() }
        while true {
            if !otherLauncher, ContinuousClock.now >= nextLauncherCheck {
                otherLauncher = hasOtherLauncher()
                nextLauncherCheck = ContinuousClock.now + .seconds(1)
            }
            let running = kill(pid, 0) == 0
            if log == nil, running { log = openLog(pid: pid, in: logs, launchedAt: launchedAt) }
            var observed: Outcome?
            if let log {
                do {
                    try log.seek(toOffset: 0)
                    let limit = 16 * 1024
                    if let data = try log.read(upToCount: limit) {
                        observed = outcome(in: data)
                        if observed == .signedIn { return (.signedIn, otherLauncher) }
                        if data.count == limit { return (nil, otherLauncher) }
                    }
                } catch { return (nil, otherLauncher) }
            }
            // A later successful login supersedes an earlier exhausted
            // challenge, including when it arrives in a separate write.
            if !running || ContinuousClock.now >= deadline { return (observed, otherLauncher) }
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return (nil, otherLauncher) }
        }
    }

    static func outcome(in data: Data) -> Outcome? {
        guard let newline = data.lastIndex(of: 0x0a) else { return nil }
        let text = String(decoding: data[...newline], as: UTF8.self)
        var repeated = false
        var exhausted = false
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", maxSplits: 2)
            guard fields.count == 3 else { continue }
            switch fields[2] {
            case "We are now logged in, stopping processing challenges":
                return .signedIn
            case "A repeated token was retrieved when disallowed. Setting to null token for failure":
                repeated = true
            case "Failed to get token to respond to login challenge" where repeated:
                exhausted = true
            default: break
            }
        }
        return exhausted ? .challengeExhausted : nil
    }

    /// The timestamp in the directory name is only precise to a second.
    /// Use the game's own open descriptor and verify the inode we open.
    private static func openLog(pid: pid_t, in logs: URL, launchedAt: Date) -> FileHandle? {
        ProcessLog.openWriter(pid: pid) { path, node in
            let created = TimeInterval(node.vst_birthtime) + TimeInterval(node.vst_birthtimensec) / 1_000_000_000
            let sameSecondOnCoarseVolume = node.vst_birthtimensec == 0
                && node.vst_birthtime == Int64(launchedAt.timeIntervalSince1970)
            guard created >= launchedAt.timeIntervalSince1970 || sameSecondOnCoarseVolume,
                  path.hasSuffix("/Login.log") else { return false }
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
            return folder.lastPathComponent.hasPrefix("Hearthstone_")
                && folder.deletingLastPathComponent().resolvingSymlinksInPath().path == logs.path
        }
    }
}

public typealias HearthstoneLoginRecovery = GameLoginRecovery

extension GameLoginRecovery {
    public mutating func record(_ observation: HearthstoneLogin.Observation, for token: LoginToken,
                                region: Region, usedCache: Bool, saved: Bool, replacing rejected: LoginToken?) {
        guard observation.isAttributable else { return }
        if observation.outcome == .signedIn {
            clear(for: token, region: region)
        } else if observation.permitsRecovery {
            recordRejection(of: token, region: region, usedCache: usedCache, saved: saved, replacing: rejected)
        }
    }
}
