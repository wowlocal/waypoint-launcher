import CryptoKit
import Darwin
import Foundation

/// Which Windows compatibility runtime launches a Windows Battle.net game.
/// The shipping Wine runtime stays the default; Mach9 is an opt-in ARM64
/// engine for Apple Silicon Macs on macOS 26.4 or later.
public enum WindowsEngine: String, Codable, CaseIterable, Sendable {
    case wine
    case mach9

    public var displayName: String {
        switch self {
        case .wine: "Wine"
        case .mach9: "Mach9"
        }
    }

    public var menuTitle: String {
        switch self {
        case .wine: "Wine"
        case .mach9: "Mach9 (Experimental)"
        }
    }
}

/// Optional user preferences for selecting a Windows runtime globally or per title.
public struct WindowsEnginePreferences: Codable, Equatable, Sendable {
    public var defaultEngine: WindowsEngine = .wine
    /// Explicit per-title user overrides keyed by `WindowsTitle.rawValue`.
    public var overrides: [String: WindowsEngine] = [:]
    /// Working engine recorded automatically when a title launches on an engine
    /// other than `defaultEngine` (e.g. sole available runtime on macOS 26.4 or
    /// after a Wine fallback), so availability changes never silently switch
    /// local save folders or trigger surprise license prompts.
    public var sticky: [String: WindowsEngine] = [:]

    public static let defaultsKey = "windowsEnginePreferences"

    public init(defaultEngine: WindowsEngine = .wine,
                overrides: [String: WindowsEngine] = [:],
                sticky: [String: WindowsEngine] = [:]) {
        self.defaultEngine = defaultEngine
        self.overrides = overrides
        self.sticky = sticky
    }

    private enum CodingKeys: String, CodingKey {
        case defaultEngine
        case overrides
        case sticky
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        defaultEngine = try container.decodeIfPresent(WindowsEngine.self, forKey: .defaultEngine) ?? .wine
        overrides = try container.decodeIfPresent([String: WindowsEngine].self, forKey: .overrides) ?? [:]
        sticky = try container.decodeIfPresent([String: WindowsEngine].self, forKey: .sticky) ?? [:]
    }

    public func explicitOverride(for title: WindowsTitle) -> WindowsEngine? {
        overrides[title.rawValue]
    }

    public func stickyEngine(for title: WindowsTitle) -> WindowsEngine? {
        sticky[title.rawValue]
    }

    public func preferred(for title: WindowsTitle) -> WindowsEngine {
        overrides[title.rawValue] ?? sticky[title.rawValue] ?? defaultEngine
    }

    /// Stores an explicit per-title runtime choice, or `nil` to follow `defaultEngine`.
    /// Explicit choices clear any automatic sticky engine and are kept distinct
    /// from the global default so toggling the default never undoes them.
    public mutating func set(_ engine: WindowsEngine?, for title: WindowsTitle) {
        sticky.removeValue(forKey: title.rawValue)
        if let engine {
            overrides[title.rawValue] = engine
        } else {
            overrides.removeValue(forKey: title.rawValue)
        }
    }

    public mutating func setDefault(_ engine: WindowsEngine) {
        defaultEngine = engine
    }

    /// Records the engine that actually launched `title`. If no explicit
    /// override is set and the launched engine differs from `defaultEngine`,
    /// preserves it as sticky so future OS/Rosetta changes do not switch away
    /// from the title's existing save directory.
    public mutating func recordLaunch(_ engine: WindowsEngine, for title: WindowsTitle) {
        guard overrides[title.rawValue] == nil else { return }
        if engine == defaultEngine {
            sticky.removeValue(forKey: title.rawValue)
        } else {
            sticky[title.rawValue] = engine
        }
    }

    public mutating func clearSticky(for title: WindowsTitle) {
        sticky.removeValue(forKey: title.rawValue)
    }

    /// Resolves the engine to use for `title`, preferring explicit override,
    /// then any sticky working prefix, then global default, and falling back
    /// only when the chosen engine is unavailable on this host or build.
    public func resolved(for title: WindowsTitle, available: (WindowsEngine) -> Bool) -> WindowsEngine? {
        let preferred = preferred(for: title)
        if available(preferred) { return preferred }
        let fallback: WindowsEngine = preferred == .wine ? .mach9 : .wine
        return available(fallback) ? fallback : nil
    }

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(Self.self, from: data)
        else { return Self() }
        return decoded
    }

    public func save(to defaults: UserDefaults = .standard) {
        if defaultEngine == .wine && overrides.isEmpty && sticky.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
            return
        }
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}

/// Pinned official Mach9 Wine bundle downloaded on demand and verified by
/// archive size, archive SHA-256, and canonical extracted tree digest.
public struct Mach9Release: Equatable, Sendable {
    typealias Fetch = @Sendable (Mach9Release, @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL

    public let version: String
    public let minimumOS: OperatingSystemVersion
    public let url: URL
    public let bytes: Int64
    public let archiveHash: String
    public let treeHash: String

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version == rhs.version
            && lhs.minimumOS.majorVersion == rhs.minimumOS.majorVersion
            && lhs.minimumOS.minorVersion == rhs.minimumOS.minorVersion
            && lhs.minimumOS.patchVersion == rhs.minimumOS.patchVersion
            && lhs.url == rhs.url
            && lhs.bytes == rhs.bytes
            && lhs.archiveHash == rhs.archiveHash
            && lhs.treeHash == rhs.treeHash
    }

    /// Mach9 0.7.0 requires macOS 27.0 or later on Apple Silicon.
    public static let v0_7_0 = Self(
        version: "0.7.0",
        minimumOS: OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0),
        url: URL(string: "https://github.com/athei/mach9/releases/download/v0.7.0/wine-v0.7.0-macos-arm64.tar.xz")!,
        bytes: 131_846_212,
        archiveHash: "b161147e6e01605fc6245657f7b8875d249e3a03c0676191186a72c6a51a5fe9",
        treeHash: "c793e8ff62af76ec97eeea66f06394d8c2f6da44f17d131da6f24c9309b74675"
    )

    /// Mach9 0.4.0 is the newest Mach9 build supporting macOS 26 (26.4+).
    public static let v0_4_0 = Self(
        version: "0.4.0",
        minimumOS: OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0),
        url: URL(string: "https://github.com/athei/mach9/releases/download/v0.4.0/wine-v0.4.0-macos-arm64.tar.xz")!,
        bytes: 131_698_496,
        archiveHash: "3b81aac9b93d5652872673b400769ec525f3bc2f1f7e2ec82c9f851d0a0db05d",
        treeHash: "6146bb936c38b20aecc529c443fbd4cc37a5ed44fe53ff8c9006625819041954"
    )

    /// Ordered newest-OS first so `forHost` selects the newest compatible release.
    /// Keep recently retired releases here so crash-recovery cleanup can still
    /// authenticate a prefix left behind by an earlier app version.
    public static let all: [Self] = [.v0_7_0, .v0_4_0]

    private static var hostIsArm64: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    public static func forHost(osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                               isArm64: Bool? = nil) -> Self? {
        guard isArm64 ?? hostIsArm64 else { return nil }
        return all.first { isAtLeast(osVersion, $0.minimumOS) }
    }

    static func isAtLeast(_ version: OperatingSystemVersion, _ minimum: OperatingSystemVersion) -> Bool {
        if version.majorVersion != minimum.majorVersion { return version.majorVersion > minimum.majorVersion }
        if version.minorVersion != minimum.minorVersion { return version.minorVersion > minimum.minorVersion }
        return version.patchVersion >= minimum.patchVersion
    }

    var cacheDirectoryName: String { "mach9-" + version }

    func prepare(in cache: URL, session: URLSession = .shared, fetch: Fetch? = nil,
                 progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws -> URL {
        let fm = FileManager.default
        try Mach9Runtime.privateDirectory(cache)
        for item in (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] {
            if item.lastPathComponent.range(of: "^\\.mach9-(extract|retired)-[A-Fa-f0-9-]{36}$", options: .regularExpression) != nil {
                try? fm.removeItem(at: item)
            }
        }
        let destination = cache.appendingPathComponent(cacheDirectoryName, isDirectory: true)
        if (try? Self.digest(destination)) == treeHash {
            var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
            var url = destination; try? url.setResourceValues(excluded)
            return destination
        }
        try Task.checkCancellation()
        progress(UpdateProgress(completedBytes: 0, totalBytes: UInt64(bytes), completedFiles: 0, totalFiles: 1))
        let archive = try await (fetch ?? { release, progress in
            try await Self.download(release, session: session, progress: progress)
        })(self, progress)
        defer { try? fm.removeItem(at: archive) }
        // No archive member is extracted or executed before authentication.
        guard try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(bytes),
              try WindowsRuntime.sha256(archive) == archiveHash else {
            throw WindowsRuntime.Failure.invalidRuntime
        }
        try Task.checkCancellation()
        progress(UpdateProgress(completedBytes: UInt64(bytes), totalBytes: UInt64(bytes), completedFiles: 1, totalFiles: 1))
        let staging = cache.appendingPathComponent(".mach9-extract-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                                   arguments: ["-xpf", archive.path, "-C", staging.path],
                                   directory: staging, environment: ["PATH": "/usr/bin:/bin"], timeout: 180)
        let wine = staging.appendingPathComponent("wine", isDirectory: true)
        guard try Self.digest(wine) == treeHash else {
            throw WindowsRuntime.Failure.invalidRuntime
        }
        try Task.checkCancellation()
        if (try? fm.attributesOfItem(atPath: destination.path)) != nil {
            // Replace an existing damaged directory or symlink atomically.
            // Swap puts the previous entry inside staging, cleaned by defer.
            if renameatx_np(AT_FDCWD, wine.path, AT_FDCWD, destination.path, UInt32(RENAME_SWAP)) != 0 {
                let retired = cache.appendingPathComponent(".mach9-retired-" + UUID().uuidString)
                try fm.moveItem(at: destination, to: retired)
                do { try fm.moveItem(at: wine, to: destination) }
                catch {
                    if (try? fm.attributesOfItem(atPath: retired.path)) != nil {
                        try? fm.moveItem(at: retired, to: destination)
                    }
                    throw error
                }
                try? fm.removeItem(at: retired)
            }
        } else {
            try fm.moveItem(at: wine, to: destination)
        }
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var url = destination; try url.setResourceValues(excluded)
        progress(UpdateProgress(completedBytes: UInt64(bytes), totalBytes: UInt64(bytes), completedFiles: 1, totalFiles: 1))
        return destination
    }

    private static func download(_ release: Mach9Release, session: URLSession,
                                 progress: @escaping @Sendable (UpdateProgress) -> Void) async throws -> URL {
        try await NetworkRetry().run { _ in
            var request = URLRequest(url: release.url)
            request.timeoutInterval = 120
            let transfer = DownloadTransfer(limiter: .shared, maximumBytes: release.bytes) { done, _ in
                progress(UpdateProgress(completedBytes: UInt64(max(0, min(release.bytes, done))),
                                        totalBytes: UInt64(release.bytes), completedFiles: 0, totalFiles: 1))
            }
            let file: URL, response: URLResponse
            do {
                (file, response) = try await transfer.download(session: session, request: request)
            } catch {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorDataLengthExceedsMaximum {
                    throw WindowsRuntime.Failure.invalidRuntime
                }
                throw error
            }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                try? FileManager.default.removeItem(at: file)
                throw HTTPFailure(status: (response as? HTTPURLResponse)?.statusCode ?? 0, url: release.url)
            }
            return file
        }
    }

    /// Removes older Mach9 caches under the global Windows lease, keeping the
    /// active engine and any version still hosting a live process.
    static func pruneEngines(in cache: URL, keeping engine: URL) {
        let fm = FileManager.default
        let current = engine.lastPathComponent
        let active = RunningProcesses.executables().map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path }
        for item in (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? [] {
            guard item.lastPathComponent != current,
                  item.lastPathComponent.range(of: "^(mach9-[0-9]+\\.[0-9]+\\.[0-9]+|\\.mach9-(extract|retired)-[A-Fa-f0-9-]{36})$", options: .regularExpression) != nil,
                  !active.contains(where: { $0.hasPrefix(item.resolvingSymlinksInPath().path + "/") }) else { continue }
            try? fm.removeItem(at: item)
        }
    }

    /// Canonical records sorted by UTF-8 name: kind, relative path, decimal POSIX
    /// permission bits, SHA-256 (regular files) or link text, all NUL-terminated.
    static func digest(_ root: URL) throws -> String {
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: root.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw WindowsRuntime.Failure.invalidRuntime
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
            default:
                throw WindowsRuntime.Failure.invalidRuntime
            }
            guard let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue else {
                throw WindowsRuntime.Failure.invalidRuntime
            }
            hash.update(data: Data("\(kind)\0\(name)\0\(mode & 0o777)\0\(contents)\0".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Configuration and lifecycle helpers for the optional Mach9 ARM64 Wine runtime.
public enum Mach9Runtime {
    public static let minimumOS = Mach9Release.all.last?.minimumOS ?? Mach9Release.v0_4_0.minimumOS

    public static var currentRelease: Mach9Release? { Mach9Release.forHost() }

    public static var isHostSupported: Bool { currentRelease != nil }

    public static var isAvailable: Bool {
        isHostSupported && WindowsRuntime.bridgeResources.map { !WindowsBridge.supportedTitles(in: $0).isEmpty } == true
    }

    static func privateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path) {
            guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                throw WindowsRuntime.Failure.invalidRuntime
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } else {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }

    /// Wine can leave its installation timestamp behind on a failed first boot.
    /// Without retiring that marker it skips copying system DLLs on every retry.
    static func resetIncompleteSetup(in prefix: URL) throws -> Bool {
        let fm = FileManager.default
        if hasSystemFiles(in: prefix) { return true }
        let marker = prefix.appendingPathComponent(".update-timestamp")
        if let info = try? fm.attributesOfItem(atPath: marker.path) {
            guard info[.type] as? FileAttributeType == .typeRegular else {
                throw WindowsRuntime.Failure.invalidRuntime
            }
            try fm.removeItem(at: marker)
        }
        return false
    }

    static func hasSystemFiles(in prefix: URL) -> Bool {
        let windows = prefix.appendingPathComponent("drive_c/windows")
        let required = ["system32/reg.exe", "system32/kernel32.dll", "system32/ntdll.dll",
                        "syswow64/kernel32.dll", "syswow64/ntdll.dll"]
        return required.allSatisfy { name in
            let path = windows.appendingPathComponent(name).path
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
            return attrs[.type] as? FileAttributeType == .typeRegular && ((attrs[.size] as? NSNumber)?.int64Value ?? 0) > 0
        }
    }

    /// Seeds Retina scaling, 96 DPI, and disables the Wine crash dialog before
    /// the first Mach9 session boots.
    static func initialUserRegistry() -> Data {
        Data("""
        WINE REGISTRY Version 2
        #arch=win64

        [Software\\\\Wine\\\\Mac Driver]
        "RetinaMode"="Y"

        [Control Panel\\\\Desktop]
        "LogPixels"=dword:00000060

        [Software\\\\Wine\\\\WineDbg]
        "ShowCrashDialog"=dword:00000000

        """.utf8)
    }

    /// Per-process rules passed to Mach9's `compatdb.so` in `WINE_COMPATDB`.
    /// Mach9's built-in defaults already enable DXMT (D3D10/11), vkd3d-proton
    /// (D3D12 on KosmicKrisp), DPI awareness, GameController raw mouse input,
    /// and suppress Gecko/Mono prompts.
    static func compatDB(for title: WindowsTitle, display: WindowsDisplay?) -> String {
        var rules = ["exe=*;dll_overrides=winemenubuilder.exe="]
        switch title {
        case .heroes:
            let fps = display?.framesPerSecond ?? 120
            // Semicolons in a compatdb value are percent-encoded as %3B.
            rules.append("exe=HeroesOfTheStorm_x64.exe;env=DXMT_CONFIG=dxgi.customVendorId=1002%3Bdxgi.customDeviceId=6810%3Bd3d11.preferredMaxFrameRate=\(fps)%3B")
        case .overwatch:
            // Hide D3D12 so Overwatch stays on DXMT's DirectX 11 path, matching
            // the explicit DX11 profile documented in WINDOWS-TITLES.md.
            rules.append("exe=Overwatch.exe;dll_overrides=d3d12,d3d12core,nvapi64,nvngx=")
        case .diabloII:
            rules.append("exe=D2R.exe;dll_overrides=nvapi64,nvngx=")
        case .diabloIV:
            rules.append("exe=Diablo IV.exe;dll_overrides=nvapi64,nvngx=")
        }
        return rules.joined(separator: "\n")
    }

    /// Builds a clean environment for Mach9. Only host localization and temp
    /// variables pass through, keeping `DYLD_*`, `WINEDLLOVERRIDES`, `VK_*`,
    /// `MESA_*`, `VKD3D_*`, `FEX_*`, and `WINE_COMPATDB_*` from leaking in.
    static func environment(for title: WindowsTitle, prefix: URL, display: WindowsDisplay?,
                            inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = inherited.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"].contains($0.key) || $0.key.hasPrefix("LC_") }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["WINEPREFIX"] = prefix.path
        env["WINEMSYNC"] = "1"
        env["WINEDEBUG"] = "-all"
        env["WINE_COMPATDB"] = compatDB(for: title, display: display)
        return env
    }
}

/// Immutable snapshot of host and bundled Windows runtime capabilities so UI
/// rendering and CLI diagnostics can resolve engine availability without
/// repeating filesystem probes on the main actor.
public struct WindowsRuntimeCapabilities: Equatable, Sendable {
    public var windowsResources: URL?
    public var bridgeResources: URL?
    public var bridgeTitles: Set<String>
    public var graphicsResources: URL?
    /// Verified SHA-256 of `WindowsGraphics/License.rtf`, cached off the main thread.
    public var graphicsLicenseHash: String?
    public var rosettaInstalled: Bool
    public var osMajor: Int
    public var osMinor: Int
    public var osPatch: Int
    public var isArm64: Bool

    public init(windowsResources: URL?, bridgeResources: URL?, bridgeTitles: Set<String>,
                graphicsResources: URL?, graphicsLicenseHash: String? = nil, rosettaInstalled: Bool,
                osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                isArm64: Bool = {
                    #if arch(arm64)
                    true
                    #else
                    false
                    #endif
                }()) {
        self.windowsResources = windowsResources
        self.bridgeResources = bridgeResources
        self.bridgeTitles = bridgeTitles
        self.graphicsResources = graphicsResources
        self.graphicsLicenseHash = graphicsLicenseHash
        self.rosettaInstalled = rosettaInstalled
        self.osMajor = osVersion.majorVersion
        self.osMinor = osVersion.minorVersion
        self.osPatch = osVersion.patchVersion
        self.isArm64 = isArm64
    }

    public var osVersion: OperatingSystemVersion {
        OperatingSystemVersion(majorVersion: osMajor, minorVersion: osMinor, patchVersion: osPatch)
    }

    public var mach9Release: Mach9Release? {
        Mach9Release.forHost(osVersion: osVersion, isArm64: isArm64)
    }

    public static func detect(in appBundle: URL? = nil) -> Self {
        let windowsResources: URL?
        let bridgeResources: URL?
        let graphicsResources: URL?
        if let appBundle {
            let contents = appBundle.appendingPathComponent("Contents", isDirectory: true)
            let resources = contents.appendingPathComponent("Resources", isDirectory: true)
            let shared = contents.appendingPathComponent("SharedSupport/Windows", isDirectory: true)
            let fm = FileManager.default
            if fm.fileExists(atPath: shared.appendingPathComponent("runtime.json").path) {
                windowsResources = shared
            } else {
                let dist = resources.appendingPathComponent("WindowsRuntime", isDirectory: true)
                windowsResources = fm.fileExists(atPath: dist.appendingPathComponent("distribution.json").path) ? dist : nil
            }
            let bridge = resources.appendingPathComponent("WindowsBridge", isDirectory: true)
            bridgeResources = fm.fileExists(atPath: bridge.appendingPathComponent("manifest.json").path) ? bridge : nil
            let graphics = resources.appendingPathComponent("WindowsGraphics", isDirectory: true)
            graphicsResources = fm.fileExists(atPath: graphics.appendingPathComponent("manifest.json").path) ? graphics : nil
        } else {
            windowsResources = WindowsRuntime.resources
            bridgeResources = WindowsRuntime.bridgeResources
            graphicsResources = WindowsGraphics.resources
        }
        let titles = bridgeResources.map { WindowsBridge.supportedTitles(in: $0) } ?? []
        let licenseHash: String? = graphicsResources.flatMap { resources in
            guard let data = try? WindowsGraphics.licenseData(from: resources) else { return nil }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return Self(windowsResources: windowsResources, bridgeResources: bridgeResources,
                    bridgeTitles: titles, graphicsResources: graphicsResources,
                    graphicsLicenseHash: licenseHash, rosettaInstalled: Rosetta.isInstalled)
    }

    public func isHostSupported(_ title: WindowsTitle, for engine: WindowsEngine) -> Bool {
        switch engine {
        case .wine:
            isArm64 && rosettaInstalled && Mach9Release.isAtLeast(osVersion, title.minimumOS)
        case .mach9:
            mach9Release != nil
        }
    }

    public func isAvailable(_ title: WindowsTitle, for engine: WindowsEngine) -> Bool {
        guard title.isEnabled, isHostSupported(title, for: engine) else { return false }
        switch engine {
        case .wine:
            return windowsResources != nil
                && (title == .heroes || bridgeTitles.contains(title.rawValue))
                && (title.backend != .d3dMetal || graphicsResources != nil)
        case .mach9:
            return bridgeResources != nil && bridgeTitles.contains(title.rawValue)
        }
    }

    public func isAnyEngineAvailable(for title: WindowsTitle) -> Bool {
        isAvailable(title, for: .wine) || isAvailable(title, for: .mach9)
    }

    public func offersChoice(for title: WindowsTitle) -> Bool {
        isAvailable(title, for: .wine) && isAvailable(title, for: .mach9)
    }

    public var offersAnyChoice: Bool {
        WindowsTitle.allCases.contains { offersChoice(for: $0) }
    }

    public func effectiveEngine(for title: WindowsTitle, preferences: WindowsEnginePreferences) -> WindowsEngine? {
        preferences.resolved(for: title) { isAvailable(title, for: $0) }
    }
}
