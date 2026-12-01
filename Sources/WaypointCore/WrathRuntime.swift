import CryptoKit
import Darwin
import Foundation

/// Launches a located Wrath client through its own ARM64 Wine engine and prefix.
public enum WrathRuntime {
    public static var isHostSupported: Bool {
        #if arch(arm64)
        ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 4, patchVersion: 0))
        #else
        false
        #endif
    }

    enum Failure: Error, LocalizedError {
        case unsupported, invalidEngine, prefixSetup, missingSystemFiles, busy, startup

        var errorDescription: String? {
            switch self {
            case .unsupported: "Wrath of the Lich King requires an Apple silicon Mac with macOS 26.4 or later."
            case .invalidEngine: "The Wrath runtime could not be verified. Try again to download a fresh copy."
            case .prefixSetup: "Wine could not prepare the Wrath prefix. Check free disk space and write access to Waypoint’s Application Support folder, then try Play again."
            case .missingSystemFiles: "Wine could not install its Windows system files. Check free space and write access, or use a shorter home folder path, then try Play again."
            case .busy: "Wrath of the Lich King is already running or starting."
            case .startup: "The Wrath client could not be started."
            }
        }
    }

    static var home: URL { WindowsRuntime.support.appendingPathComponent("Wrath", isDirectory: true) }

    public static func running(in directory: URL, processes: [(pid: pid_t, path: String)]? = nil) -> [Int32] {
        WineProcesses.matching(in: directory, runtime: nil,
                               names: ["wow.exe"], processes: processes)
    }

    public static func launch(in directory: URL,
                              progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws -> Int32 {
        try await launch(in: directory, home: home, progress: progress)
    }

    static func launch(in directory: URL, home: URL, fetch: Mach9Release.Fetch? = nil,
                       progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws -> Int32 {
        guard isHostSupported else { throw Failure.unsupported }
        _ = try WrathClient.executable(in: directory)
        try privateDirectory(home)
        let lease = try PrefixLease(file: home.appendingPathComponent("launch.lock"))
        defer { lease.release() }
        let engines = home.appendingPathComponent("Engines", isDirectory: true)
        let processes = RunningProcesses.executables()
        guard running(in: directory, processes: processes).isEmpty,
              WineProcesses.matching(in: nil, runtime: engines, names: ["wow.exe"], processes: processes).isEmpty else {
            throw Failure.busy
        }
        try privateDirectory(engines)
        let engine = try await Mach9Release.qualified.prepare(in: engines, fetch: fetch, progress: progress)
        let wine = engine.appendingPathComponent("bin/wine")
        let prefix = home.appendingPathComponent("prefix-v1", isDirectory: true)
        try privateDirectory(prefix)
        let env = environment(prefix: prefix)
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
        let game = try WrathClient.executable(in: directory)
        guard running(in: directory).isEmpty else { throw Failure.busy }
        let pid = try Spawn.detached(executable: wine, arguments: [game.path], workingDirectory: directory, environment: env)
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
            throw Failure.startup
        }.value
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

    func prepare(in cache: URL, fetch: Fetch? = nil,
                 progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL {
        let fm = FileManager.default
        let destination = cache.appendingPathComponent("mach9-" + version, isDirectory: true)
        if (try? Self.digest(destination)) == treeHash { return destination }
        try Task.checkCancellation()
        progress(UpdateProgress(completedBytes: 0, totalBytes: UInt64(bytes), completedFiles: 0, totalFiles: 1))
        let archive = try await (fetch ?? Self.download)(self, progress)
        defer { try? fm.removeItem(at: archive) }
        guard try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(bytes),
              try WindowsRuntime.sha256(archive) == archiveHash else { throw WrathRuntime.Failure.invalidEngine }
        try Task.checkCancellation()
        let staging = cache.appendingPathComponent(".extract", isDirectory: true)
        // The caller holds the Wrath launch lock. Clean only our own interrupted extraction.
        if (try? fm.attributesOfItem(atPath: staging.path)) != nil { try fm.removeItem(at: staging) }
        try WrathRuntime.privateDirectory(staging)
        defer { try? fm.removeItem(at: staging) }
        try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                                   arguments: ["-xpf", archive.path, "-C", staging.path],
                                   directory: staging, environment: ["PATH": "/usr/bin:/bin"], timeout: 180)
        let wine = staging.appendingPathComponent("wine", isDirectory: true)
        guard try Self.digest(wine) == treeHash else { throw WrathRuntime.Failure.invalidEngine }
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
        progress(UpdateProgress(completedBytes: UInt64(bytes), totalBytes: UInt64(bytes), completedFiles: 1, totalFiles: 1))
        return destination
    }

    private static let download: Fetch = { release, progress in
        try await NetworkRetry().run { _ in
            var request = URLRequest(url: release.url)
            request.timeoutInterval = 120
            let transfer = DownloadTransfer(limiter: .shared, maximumBytes: release.bytes) { done, _ in
                progress(UpdateProgress(completedBytes: UInt64(max(0, done)), totalBytes: UInt64(release.bytes),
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
            throw WrathRuntime.Failure.invalidEngine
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
            default: throw WrathRuntime.Failure.invalidEngine
            }
            guard let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else { throw WrathRuntime.Failure.invalidEngine }
            hash.update(data: Data("\(kind)\0\(name)\0\(mode & 0o777)\0\(contents)\0".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
