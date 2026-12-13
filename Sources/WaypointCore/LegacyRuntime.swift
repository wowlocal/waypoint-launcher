import CryptoKit
import Darwin
import Foundation

/// Launches a located legacy client through Waypoint's own ARM64 Wine engine,
/// with one prefix per edition so the releases never share Windows settings.
public enum LegacyRuntime {
    public static var isHostSupported: Bool {
        #if arch(arm64)
        ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 4, patchVersion: 0))
        #else
        false
        #endif
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case unsupported(LegacyClient.Edition), invalidEngine, prefixSetup, missingSystemFiles,
             busy(LegacyClient.Edition), startup(LegacyClient.Edition)

        public var errorDescription: String? {
            switch self {
            case .unsupported(let edition): "\(edition.shortName) requires an Apple silicon Mac with macOS 26.4 or later."
            case .invalidEngine: "Waypoint couldn’t verify the Windows runtime for this game. Try Play again to download a fresh copy."
            case .prefixSetup: "Waypoint couldn’t prepare Windows for this game. Check free disk space and write access to Waypoint’s Application Support folder, then try Play again."
            case .missingSystemFiles: "Waypoint couldn’t install the Windows system files for this game. Check free space and write access, or use a shorter home folder path, then try Play again."
            case .busy(let edition): "\(edition.shortName) is already running or starting. Quit it, then try Play again."
            case .startup(let edition): "\(edition.shortName) closed before it finished starting. Try Play again."
            }
        }
    }

    /// Named before the other editions were supported. Every edition shares its
    /// engine cache, and Wrath keeps its original prefix.
    static var home: URL { WindowsRuntime.support.appendingPathComponent("Wrath", isDirectory: true) }

    static func prefixName(for edition: LegacyClient.Edition) -> String {
        edition == .wrath ? "prefix-v1" : "prefix-\(edition.rawValue)-v1"
    }

    /// Cataclysm uses Direct3D 9 unless Config.wtf names an API; the measured
    /// profile is Direct3D 11. The client then saves that choice itself, and
    /// an API the player chose in Config.wtf is left alone.
    static func arguments(for edition: LegacyClient.Edition, configuredAPI: String?) -> [String] {
        edition.graphics == .direct3D11 && configuredAPI == nil ? ["-d3d11"] : []
    }

    public static func running(in directory: URL, processes: [(pid: pid_t, path: String)]? = nil) -> [Int32] {
        WineProcesses.matching(in: directory, runtime: nil,
                               names: ["wow.exe"], processes: processes)
    }

    public static func launch(_ edition: LegacyClient.Edition, in directory: URL,
                              progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws -> Int32 {
        try await launch(edition, in: directory, home: home, progress: progress)
    }

    static func launch(_ edition: LegacyClient.Edition, in directory: URL, home: URL, fetch: Mach9Release.Fetch? = nil,
                       release: Mach9Release = .qualified,
                       progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws -> Int32 {
        guard isHostSupported else { throw Failure.unsupported(edition) }
        _ = try LegacyClient.executable(in: directory, edition: edition)
        try privateDirectory(home)
        // One lease per edition: different releases prepare and run side by side,
        // and only a second start of the same release is refused.
        let lease: PrefixLease
        do { lease = try PrefixLease(file: home.appendingPathComponent("launch-\(prefixName(for: edition)).lock")) }
        catch { throw Failure.busy(edition) }
        defer { lease.release() }
        let engines = home.appendingPathComponent("Engines", isDirectory: true)
        let processes = RunningProcesses.executables()
        guard running(in: directory, processes: processes).isEmpty,
              running(edition, engines: engines, processes: processes).isEmpty else {
            throw Failure.busy(edition)
        }
        try privateDirectory(engines)
        // Shared by every edition; concurrent first starts share one download.
        let engine = try await release.prepare(in: engines, fetch: fetch, progress: progress)
        let wine = engine.appendingPathComponent("bin/wine")
        let prefix = home.appendingPathComponent(prefixName(for: edition), isDirectory: true)
        try privateDirectory(prefix)
        let env = environment(prefix: prefix)
        // The download can take minutes: check again just before stopping
        // what is left in this release's prefix (a client that was force
        // quit), which would otherwise hold up the start.
        let now = RunningProcesses.executables()
        guard running(in: directory, processes: now).isEmpty,
              running(edition, engines: engines, processes: now).isEmpty else {
            throw Failure.busy(edition)
        }
        try? await ChildCommand.run(executable: engine.appendingPathComponent("bin/wineserver"), arguments: ["-k"],
                                    directory: prefix, environment: env, timeout: 15)
        let ready = prefix.appendingPathComponent(".waypoint-mach9-v0.4.0")
        let complete = try resetIncompleteSetup(in: prefix)
        if !complete || !FileManager.default.fileExists(atPath: ready.path)
            || !FileManager.default.fileExists(atPath: prefix.appendingPathComponent("user.reg").path) {
            do {
                try await ChildCommand.run(executable: wine, arguments: ["reg", "add", #"HKCU\Software\Wine\Mac Driver"#,
                    "/v", "RetinaMode", "/t", "REG_SZ", "/d", "Y", "/f"], directory: prefix, environment: env, timeout: 180)
            } catch ChildCommand.Failure.failed(53) {
                // STATUS_DLL_NOT_FOUND. For example, a very long engine path can
                // prevent Wine setup from copying its own Windows system DLLs.
                throw Failure.missingSystemFiles
            } catch is ChildCommand.Failure {
                throw Failure.prefixSetup
            }
            guard hasSystemFiles(in: prefix) else { throw Failure.missingSystemFiles }
            try Data().write(to: ready, options: .atomic)
        }
        try Task.checkCancellation()
        // The user may have moved or replaced the client during the component download.
        let game = try LegacyClient.executable(in: directory, edition: edition)
        guard running(in: directory).isEmpty else { throw Failure.busy(edition) }
        let launchArguments = arguments(for: edition, configuredAPI: LegacyServerSettings.configuredGraphicsAPI(in: directory))
        let pid = try Spawn.detached(executable: wine, arguments: [game.path] + launchArguments,
                                     workingDirectory: directory, environment: env)
        // A spawned game is independent of the UI task. Finish identifying it
        // even if the starter is cancelled immediately after posix_spawn.
        return try await Task.detached {
            for _ in 0..<100 {
                if let gamePID = WineProcesses.matching(in: directory, runtime: engines, names: ["wow.exe"]).first {
                    return gamePID
                }
                if kill(pid, 0) != 0 && errno == ESRCH { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw Failure.startup(edition)
        }.value
    }

    /// The same release started by Waypoint from any folder: it would share this edition's prefix.
    static func running(_ edition: LegacyClient.Edition, engines: URL,
                        processes: [(pid: pid_t, path: String)]) -> [Int32] {
        WineProcesses.matching(in: nil, runtime: engines, names: ["wow.exe"], processes: processes).filter { pid in
            guard let folder = WineProcesses.currentDirectory(of: pid) else { return true }
            return (try? LegacyClient.identify(in: folder).edition) ?? edition == edition
        }
    }

    /// Wine can leave its installation timestamp behind on a failed first boot.
    /// Without retiring that marker it skips copying system DLLs on every retry.
    static func resetIncompleteSetup(in prefix: URL) throws -> Bool {
        let fm = FileManager.default
        if hasSystemFiles(in: prefix) { return true }
        let marker = prefix.appendingPathComponent(".update-timestamp")
        if let info = try? fm.attributesOfItem(atPath: marker.path) {
            guard info[.type] as? FileAttributeType == .typeRegular else { throw Failure.prefixSetup }
            try fm.removeItem(at: marker)
        }
        return false
    }

    private static func hasSystemFiles(in prefix: URL) -> Bool {
        let windows = prefix.appendingPathComponent("drive_c/windows")
        let required = ["system32/reg.exe", "system32/kernel32.dll", "system32/ntdll.dll",
                        "syswow64/kernel32.dll", "syswow64/ntdll.dll"]
        return required.allSatisfy { name in
            let path = windows.appendingPathComponent(name).path
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
            return attrs[.type] as? FileAttributeType == .typeRegular && ((attrs[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
    }

    static func environment(prefix: URL, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        // Keep host localization and temp directories. Other Wine installations and
        // Waypoint's Battle.net launch credentials have no part in this login flow.
        // The same environment was measured best for every edition: the Direct3D 9
        // releases use mtld3d with an uncapped runtime, and the Direct3D 11 ones
        // keep Mach9's DXMT defaults, which pace frames to the display.
        var env = inherited.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"].contains($0.key) || $0.key.hasPrefix("LC_") }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["WINEPREFIX"] = prefix.path
        env["WINE_COMPATDB"] = "exe=Wow.exe;d3d9=mtld3d"
        env["MTLD3D_CONFIG"] = "render.scale=1.0;present.maxFps=0;color.hdr.enable=false"
        env["WINEDLLOVERRIDES"] = "mscoree,mshtml="
        env["WINEDEBUG"] = "-all"
        return env
    }

    static func privateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path) {
            guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw Failure.invalidEngine }
        } else {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

/// The archive is checked before invoking tar. Its expanded contents are authenticated
/// again on reuse, including relative symlink targets and executable modes.
struct Mach9Release: Sendable {
    typealias Fetch = @Sendable (Mach9Release, @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL
    let version: String
    let url: URL
    let bytes: Int64
    let archiveHash: String
    let treeHash: String

    static let qualified = Self(
        version: "0.4.0",
        url: URL(string: "https://github.com/athei/mach9/releases/download/v0.4.0/wine-v0.4.0-macos-arm64.tar.xz")!,
        bytes: 131_698_496,
        archiveHash: "3b81aac9b93d5652872673b400769ec525f3bc2f1f7e2ec82c9f851d0a0db05d",
        treeHash: "6146bb936c38b20aecc529c443fbd4cc37a5ed44fe53ff8c9006625819041954"
    )

    /// Returns the verified engine, downloading it only when the cache doesn't
    /// verify. Concurrent requests for the same engine in the same cache join one
    /// download and verification, and each sees its progress.
    func prepare(in cache: URL, fetch: Fetch? = nil,
                 progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL {
        let key = cache.standardizedFileURL.path + "\0" + version + "\0" + treeHash
        let engine = try await SharedPreparation.engines.run(key: key, progress: progress) { progress in
            try await prepareAlone(in: cache, fetch: fetch, progress: progress)
        }
        try Task.checkCancellation()
        return engine
    }

    private func prepareAlone(in cache: URL, fetch: Fetch?,
                              progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let destination = cache.appendingPathComponent("mach9-" + version, isDirectory: true)
        // Another Waypoint process may be filling the same cache: wait for it.
        let lease = try await Self.cacheLease(cache.appendingPathComponent(".lock"))
        defer { lease.release() }
        if (try? Self.digest(destination)) == treeHash { return destination }
        try Task.checkCancellation()
        Log.notice(.launch, "legacy_engine_download", nil, ["version": version, "bytes": bytes])
        progress(UpdateProgress(completedBytes: 0, totalBytes: UInt64(bytes), completedFiles: 0, totalFiles: 1))
        let archive = try await (fetch ?? Self.download)(self, progress)
        defer { try? fm.removeItem(at: archive) }
        guard try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(bytes),
              try WindowsRuntime.sha256(archive) == archiveHash else { throw LegacyRuntime.Failure.invalidEngine }
        try Task.checkCancellation()
        let staging = cache.appendingPathComponent(".extract", isDirectory: true)
        // The cache lock is held. Clean only our own interrupted extraction.
        if (try? fm.attributesOfItem(atPath: staging.path)) != nil { try fm.removeItem(at: staging) }
        try LegacyRuntime.privateDirectory(staging)
        defer { try? fm.removeItem(at: staging) }
        try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                                   arguments: ["-xpf", archive.path, "-C", staging.path],
                                   directory: staging, environment: ["PATH": "/usr/bin:/bin"], timeout: 180)
        let wine = staging.appendingPathComponent("wine", isDirectory: true)
        guard try Self.digest(wine) == treeHash else { throw LegacyRuntime.Failure.invalidEngine }
        try Task.checkCancellation()
        if (try? fm.attributesOfItem(atPath: destination.path)) != nil {
            // The replacement is complete and verified. Swap it atomically; the
            // previous tree now lives under staging and gets removed by the defer.
            guard renameatx_np(AT_FDCWD, wine.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else {
            try fm.moveItem(at: wine, to: destination)
        }
        Log.notice(.launch, "legacy_engine_ready", nil, ["version": version])
        progress(UpdateProgress(completedBytes: UInt64(bytes), totalBytes: UInt64(bytes), completedFiles: 1, totalFiles: 1))
        return destination
    }

    /// Waits while another process holds the cache, without blocking a thread.
    private static func cacheLease(_ file: URL) async throws -> PrefixLease {
        while true {
            if let lease = try? PrefixLease(file: file) { return lease }
            // Held elsewhere, or not openable at all, which waiting won't fix.
            let probe = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard probe >= 0 else { throw LegacyRuntime.Failure.prefixSetup }
            close(probe)
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private static let download: Fetch = { release, progress in
        try await NetworkRetry().run { _ in
            var request = URLRequest(url: release.url)
            request.timeoutInterval = 120
            let transfer = DownloadTransfer(limiter: .shared, maximumBytes: release.bytes) { done, _ in
                progress(UpdateProgress(completedBytes: UInt64(min(release.bytes, max(0, done))), totalBytes: UInt64(release.bytes),
                                        completedFiles: 0, totalFiles: 1))
            }
            let (file, response) = try await transfer.download(session: .shared, request: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                try? FileManager.default.removeItem(at: file)
                throw HTTPFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, url: release.url)
            }
            return file
        }
    }

    /// Canonical records sorted by UTF-8 name: kind, relative path, decimal POSIX
    /// permission bits, SHA-256 (regular files) or link text, all NUL-terminated.
    static func digest(_ root: URL) throws -> String {
        let fm = FileManager.default
        guard try fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType == .typeDirectory else {
            throw LegacyRuntime.Failure.invalidEngine
        }
        let names = try fm.subpathsOfDirectory(atPath: root.path).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var hash = SHA256()
        for name in names {
            try Task.checkCancellation()
            let file = root.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: file.path)
            let type = attrs[.type] as? FileAttributeType
            if type == .typeDirectory { continue }
            let kind: String, contents: String
            switch type {
            case .typeRegular:
                kind = "f"; contents = try WindowsRuntime.sha256(file)
            case .typeSymbolicLink:
                kind = "l"; contents = try fm.destinationOfSymbolicLink(atPath: file.path)
            default: throw LegacyRuntime.Failure.invalidEngine
            }
            guard let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else { throw LegacyRuntime.Failure.invalidEngine }
            hash.update(data: Data("\(kind)\0\(name)\0\(mode & 0o777)\0\(contents)\0".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// One in-flight preparation per key. Later callers join it instead of starting
/// another download, and are told its latest progress at once. A caller that
/// is cancelled stops waiting at once; the download goes on for the others,
/// and, when there are none, still finishes into the cache for the next Play.
final class SharedPreparation: @unchecked Sendable {
    static let engines = SharedPreparation()

    typealias Progress = @Sendable (UpdateProgress) -> Void

    private final class Entry: @unchecked Sendable {
        var observers: [UUID: Progress] = [:]
        var waiters: [UUID: CheckedContinuation<URL, Error>] = [:]
        var latest: UpdateProgress?
    }

    private let lock = NSLock()
    private var inFlight: [String: Entry] = [:]

    /// Whether a preparation for `key` is running, for tests.
    func isRunning(_ key: String) -> Bool { lock.withLock { inFlight[key] != nil } }

    func run(key: String, progress: @escaping Progress,
             work: @escaping @Sendable (@escaping Progress) async throws -> URL) async throws -> URL {
        let id = UUID()
        defer { lock.withLock { inFlight[key]?.observers[id] = nil } }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                let (latest, start): (UpdateProgress?, Entry?) = lock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return (nil, nil)
                    }
                    if let entry = inFlight[key] {
                        entry.observers[id] = progress
                        entry.waiters[id] = continuation
                        return (entry.latest, nil)
                    }
                    let entry = Entry()
                    entry.observers[id] = progress
                    entry.waiters[id] = continuation
                    inFlight[key] = entry
                    return (nil, entry)
                }
                if let latest { progress(latest) }
                guard let entry = start else { return }
                // Detached: no one caller's cancellation stops the others' download.
                Task.detached { [self] in
                    let result: Result<URL, Error>
                    do {
                        result = .success(try await work { update in
                            let observers = self.lock.withLock {
                                entry.latest = update
                                return Array(entry.observers.values)
                            }
                            for observer in observers { observer(update) }
                        })
                    } catch {
                        result = .failure(error)
                    }
                    let waiters = lock.withLock {
                        if inFlight[key] === entry { inFlight[key] = nil }
                        defer { entry.waiters.removeAll() }
                        return Array(entry.waiters.values)
                    }
                    for waiter in waiters { waiter.resume(with: result) }
                }
            }
        } onCancel: {
            let waiter = lock.withLock { inFlight[key]?.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}
