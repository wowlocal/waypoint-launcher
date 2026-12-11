import Foundation
import CryptoKit
import Darwin

public struct WindowsDisplay: Equatable, Sendable {
    public var width: Int
    public var height: Int
    public var framesPerSecond: Int
    public init(width: Int, height: Int, framesPerSecond: Int) {
        self.width = width; self.height = height
        self.framesPerSecond = min(240, max(30, framesPerSecond))
    }
}

struct WindowsLaunchTarget: Equatable, Sendable {
    var install: ProductInstall
    var resources: URL?
    var display: WindowsDisplay?
    var bridgeResources: URL? = nil
    var graphicsResources: URL? = nil
    var engine: WindowsEngine = .wine
    var mach9Release: Mach9Release? = nil
}

public enum WindowsRuntime {
    public static var resources: URL? {
        let fm = FileManager.default
        if let url = Bundle.main.sharedSupportURL?.appendingPathComponent("Windows"),
           fm.fileExists(atPath: url.appendingPathComponent("runtime.json").path) { return url }
        if let url = Bundle.main.resourceURL?.appendingPathComponent("WindowsRuntime"),
           fm.fileExists(atPath: url.appendingPathComponent("distribution.json").path) { return url }
        return nil
    }

    public static var bridgeResources: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("WindowsBridge"),
              FileManager.default.fileExists(atPath: url.appendingPathComponent("manifest.json").path) else { return nil }
        return url
    }

    static var isHostSupported: Bool {
        #if arch(arm64)
        ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0))
            && Rosetta.isInstalled
        #else
        false
        #endif
    }

    public static var isAvailable: Bool { isHostSupported && resources != nil }

    static let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Waypoint", isDirectory: true)

    enum Failure: Error, LocalizedError, Equatable {
        case unavailable, unsupportedHost(WindowsTitle), unsupportedMach9Host, missingSystemFiles, busy, invalidRuntime, startup
        var errorDescription: String? {
            switch self {
            case .unavailable: "Windows game components are unavailable in this build of Waypoint."
            case .unsupportedHost(let title): "The Windows version of \(title.displayName) requires an Apple silicon Mac with macOS \(title.minimumOS.majorVersion).\(title.minimumOS.minorVersion) or later and Rosetta."
            case .unsupportedMach9Host: "Mach9 requires an Apple silicon Mac with macOS \(Mach9Runtime.minimumOS.majorVersion).\(Mach9Runtime.minimumOS.minorVersion) or later."
            case .missingSystemFiles: "Wine could not install its Windows system files. Check free space and write access, or use a shorter home folder path, then try Play again."
            case .busy: "A Windows game is already running or starting."
            case .invalidRuntime: "The Windows game components could not be verified. Try again to download a fresh copy."
            case .startup: "The Windows game closed before finishing startup."
            }
        }
    }

    private struct Manifest: Decodable {
        var recipe: Int
        var wineSourceSHA256: String
        var dxmtSHA256: String
        var files: [String: String]
        var symlinks: [String: String]?
        var fileModes: [String: Int]?
    }

    /// Copy a sealed, bundled runtime into an immutable version directory.
    /// A game can outlive Waypoint or a Sparkle update of the app bundle.
    static func installRuntime(from resources: URL, cacheRoot: URL? = nil) throws -> URL {
        let data = try Data(contentsOf: resources.appendingPathComponent("runtime.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: data)
        guard manifest.recipe == 1,
              manifest.wineSourceSHA256 == "ac99c8ca4b3848f3e81784135f023df266b61c2345726ea55a50b3e030dd6872",
              manifest.dxmtSHA256 == "8f260e36b5739e68f3bad613381441385c4dc7b85b78ba8de653d5a6a264529d",
              manifest.files["wine/bin/wine"] != nil,
              manifest.files["waypoint-launch-options.exe"] != nil else { throw Failure.invalidRuntime }
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let parent = cacheRoot ?? support.appendingPathComponent("Runtimes", isDirectory: true)
        let destination = parent.appendingPathComponent("heroes-\(id)", isDirectory: true)
        let fm = FileManager.default
        if (try? Data(contentsOf: destination.appendingPathComponent("runtime.json"))) == data,
           (try? verify(manifest, in: destination)) != nil {
            return destination
        }
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".heroes-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: resources, to: staging)
        try verify(manifest, in: staging)
        // A cleaner may have removed a cached component. Repair from the
        // sealed app atomically, preserving the old copy if the move fails.
        let retired = parent.appendingPathComponent(".retired-\(UUID().uuidString)")
        if fm.fileExists(atPath: destination.path) { try fm.moveItem(at: destination, to: retired) }
        do { try fm.moveItem(at: staging, to: destination) }
        catch {
            if fm.fileExists(atPath: retired.path) { try? fm.moveItem(at: retired, to: destination) }
            throw error
        }
        try? fm.removeItem(at: retired)
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        var url = destination; try url.setResourceValues(excluded)
        return destination
    }

    private static func verify(_ manifest: Manifest, in root: URL) throws {
        let fm = FileManager.default
        let allowed = Set(manifest.files.keys).union(manifest.symlinks?.keys.map { $0 } ?? []).union(["runtime.json"])
        // FileManager's URL enumerator canonicalizes /var to /private/var on
        // macOS. Relative-path enumeration preserves manifest names directly.
        guard let entries = fm.enumerator(atPath: root.path) else { throw Failure.invalidRuntime }
        for case let name as String in entries {
            let entry = root.appendingPathComponent(name)
            let type = try fm.attributesOfItem(atPath: entry.path)[.type] as? FileAttributeType
            if type != .typeDirectory {
                guard allowed.contains(name) else { throw Failure.invalidRuntime }
            }
        }
        func file(_ name: String) throws -> URL {
            guard !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else { throw Failure.invalidRuntime }
            let file = root.appendingPathComponent(name)
            guard file.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
                throw Failure.invalidRuntime
            }
            return file
        }
        for (name, expected) in manifest.files {
            let file = try file(name)
            guard (try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular else {
                throw Failure.invalidRuntime
            }
            let hash = try sha256(file)
            guard hash == expected else { throw Failure.invalidRuntime }
        }
        for (name, expected) in manifest.symlinks ?? [:] {
            let file = try file(name)
            guard try fm.destinationOfSymbolicLink(atPath: file.path) == expected else { throw Failure.invalidRuntime }
        }
        for (name, expected) in manifest.fileModes ?? [:] {
            let file = try file(name)
            guard (try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == expected else {
                throw Failure.invalidRuntime
            }
        }
    }

    /// Whether a pre-handoff Mach9 preparation failure is safe to retry with
    /// Wine (excludes user/URL cancellation and busy/concurrent launch conflicts).
    public static func canFallbackToWine(after error: Error) -> Bool {
        if Task.isCancelled || NetworkRetry.isCancellation(error) { return false }
        if case Failure.busy = error { return false }
        return true
    }

    /// Whether the title's prefix for `engine` has completed initialization at
    /// least once (and may therefore contain local saves or settings).
    public static func hasInitializedPrefix(for title: WindowsTitle, engine: WindowsEngine,
                                            supportRoot: URL? = nil) -> Bool {
        let root = supportRoot ?? support
        let home = root.appendingPathComponent("Windows/\(title.prefixFolder)", isDirectory: true)
        let folder = engine == .mach9 ? "prefix-mach9-v1" : "prefix-v1"
        let marker = engine == .mach9 ? ".waypoint-mach9-ready-v1" : ".waypoint-ready-v1"
        return FileManager.default.fileExists(atPath: home.appendingPathComponent("\(folder)/\(marker)").path)
    }

    /// Recover ticket cleanup when the game outlived the app that launched it.
    public static func cleanupAfterExit(install: ProductInstall, engine: WindowsEngine? = nil) async {
        guard WindowsTitle.forInstall(install)?.isEnabled == true else { return }
        let engines = engine.map { [$0] } ?? WindowsEngine.allCases
        for candidate in engines {
            let target = WindowsLaunchTarget(install: install, resources: support, display: nil, engine: candidate)
            guard let session = try? WindowsGameSession(target: target) else { continue }
            await session.recoverExitCleanup()
        }
    }

    static func sha256(_ file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Holds a prefix lease from preparation through game exit. The prefix is
/// Waypoint-owned; another launcher's credentials or bottle are never read.
public typealias WindowsHeroes = WindowsRuntime
public typealias WindowsHeroesSession = WindowsGameSession

public actor WindowsGameSession {
    private let target: WindowsLaunchTarget
    private let supportRoot: URL
    private let title: WindowsTitle
    private let globalLease: PrefixLease
    private var titleHelper: URL?
    private var graphics: URL?
    private var metalWineRoot: URL?
    private let lease: PrefixLease
    private let prefix: URL
    private var runtime: URL?
    private var mach9Root: URL?
    private let mach9Fetch: Mach9Release.Fetch?
    private var launched = false
    private var bridgePrepared = false
    private var cleanupTask: Task<Void, Never>?
    private var prefixValidated = false

    func matches(_ target: WindowsLaunchTarget) -> Bool { self.target == target }

    init(target: WindowsLaunchTarget, supportRoot: URL = WindowsRuntime.support,
         mach9Fetch: Mach9Release.Fetch? = nil) throws {
        guard let title = WindowsTitle.forInstall(target.install) else { throw LaunchError.unsupported(target.install.productCode) }
        self.target = target
        self.supportRoot = supportRoot
        self.title = title
        self.mach9Fetch = mach9Fetch
        let windows = supportRoot.appendingPathComponent("Windows", isDirectory: true)
        if let type = try? FileManager.default.attributesOfItem(atPath: windows.path)[.type] as? FileAttributeType,
           type != .typeDirectory { throw WindowsRuntime.Failure.invalidRuntime }
        try FileManager.default.createDirectory(at: windows, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        globalLease = try PrefixLease(file: windows.appendingPathComponent("launch.lock"))
        let home = windows.appendingPathComponent(title.prefixFolder, isDirectory: true)
        if (try? FileManager.default.attributesOfItem(atPath: home.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw WindowsHeroes.Failure.invalidRuntime
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                              attributes: [.posixPermissions: 0o700])
        lease = try PrefixLease(file: home.appendingPathComponent("launch.lock"))
        prefix = home.appendingPathComponent(target.engine == .mach9 ? "prefix-mach9-v1" : "prefix-v1", isDirectory: true)
    }

    func prepare(progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in }) async throws {
        guard title.isEnabled else { throw LaunchError.unsupported(title.displayName) }
        guard title.isHostSupported(for: target.engine) else {
            throw target.engine == .mach9 ? WindowsRuntime.Failure.unsupportedMach9Host : WindowsRuntime.Failure.unsupportedHost(title)
        }
        let root = URL(fileURLWithPath: target.install.installPath, isDirectory: true)
        try target.install.platform.validate(install: target.install)
        // A game may have outlived a previous Waypoint process, including a
        // game installed in another folder. Do not remap its shared H: drive.
        guard WineProcesses.gameCore(in: root, title: title).isEmpty,
              WineProcesses.ownedGames(runtimeCache: supportRoot.appendingPathComponent("Runtimes")).isEmpty
        else { throw WindowsHeroes.Failure.busy }
        if (try? FileManager.default.attributesOfItem(atPath: prefix.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw WindowsHeroes.Failure.invalidRuntime
        }
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: prefix.path)
        prefixValidated = true
        var backup = URLResourceValues(); backup.isExcludedFromBackup = true
        var prefixURL = prefix; try prefixURL.setResourceValues(backup)
        let runtimesRoot = supportRoot.appendingPathComponent("Runtimes", isDirectory: true)
        let needsSetup: Bool
        let wineReadyMarker: (file: URL, contents: String)
        let graphicsReadyMarker: (file: URL, contents: String)?
        if target.engine == .mach9 {
            guard let release = target.mach9Release ?? Mach9Release.forHost() else {
                throw WindowsRuntime.Failure.unsupportedMach9Host
            }
            guard let bridge = target.bridgeResources ?? WindowsRuntime.bridgeResources,
                  WindowsBridge.supports(title, in: bridge) else {
                throw WindowsRuntime.Failure.unavailable
            }
            let preparedHelper = try WindowsBridge.install(from: bridge, cache: supportRoot.appendingPathComponent("Bridges"))
            let preparedMach9 = try await release.prepare(in: runtimesRoot, fetch: mach9Fetch, progress: progress)
            // Commit engine and bridge together so cancellation never boots an
            // empty prefix with partial state.
            mach9Root = preparedMach9
            titleHelper = preparedHelper
            let ready = prefix.appendingPathComponent(".waypoint-mach9-ready-v1")
            let identity = "\(release.cacheDirectoryName)\n\(release.treeHash)\n"
            let previous = try? String(contentsOf: ready, encoding: .utf8)
            let previousDir = previous?.split(whereSeparator: \.isNewline).first.map(String.init)
            let complete = try Mach9Runtime.resetIncompleteSetup(in: prefix)
            needsSetup = !complete || previous != identity || !FileManager.default.fileExists(atPath: prefix.appendingPathComponent("user.reg").path)
            if needsSetup {
                if let previousDir, previousDir.range(of: "^mach9-[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil {
                    let currentServer = wineRoot.appendingPathComponent("bin/wineserver")
                    let previousRoot = runtimesRoot.appendingPathComponent(previousDir, isDirectory: true)
                    let previousVerified: URL? = {
                        guard previousDir != release.cacheDirectoryName,
                              let expected = Mach9Release.all.first(where: { $0.cacheDirectoryName == previousDir })?.treeHash,
                              (try? Mach9Release.digest(previousRoot)) == expected else { return nil }
                        let server = previousRoot.appendingPathComponent("bin/wineserver")
                        return FileManager.default.isExecutableFile(atPath: server.path) ? server : nil
                    }()
                    let usableServer = previousVerified ?? currentServer
                    if FileManager.default.isExecutableFile(atPath: usableServer.path) {
                        try? await ChildCommand.run(executable: usableServer, arguments: ["-k"], directory: prefix, environment: environment)
                        if previousVerified != nil {
                            // A retired Mach9 build from an older macOS release may fail to run
                            // after an OS upgrade; fall back to the verified active wineserver.
                            if (try? await ChildCommand.run(executable: usableServer, arguments: ["-w"], directory: prefix, environment: environment, timeout: 15)) == nil,
                               FileManager.default.isExecutableFile(atPath: currentServer.path) {
                                try? await ChildCommand.run(executable: currentServer, arguments: ["-k"], directory: prefix, environment: environment)
                                try await ChildCommand.run(executable: currentServer, arguments: ["-w"], directory: prefix, environment: environment, timeout: 15)
                            }
                        } else {
                            try await ChildCommand.run(executable: usableServer, arguments: ["-w"], directory: prefix, environment: environment, timeout: 15)
                        }
                    }
                }
                let registry = prefix.appendingPathComponent("user.reg")
                if !FileManager.default.fileExists(atPath: registry.path) {
                    try Mach9Runtime.initialUserRegistry().write(to: registry, options: .atomic)
                }
                do {
                    try await ChildCommand.run(executable: wine, arguments: ["wineboot", "-u"], directory: prefix,
                                               environment: environment, timeout: 180)
                } catch ChildCommand.Failure.failed(53) {
                    throw WindowsRuntime.Failure.missingSystemFiles
                }
                guard Mach9Runtime.hasSystemFiles(in: prefix) else { throw WindowsRuntime.Failure.missingSystemFiles }
            }
            wineReadyMarker = (ready, identity)
            graphicsReadyMarker = nil
        } else {
            let resources: URL
            if let custom = UserDefaults.standard.string(forKey: "windowsRuntimeOverride") {
                // An explicit local choice lets users run their own compatible
                // LGPL builds. Never weaken verification of downloaded components.
                guard custom.hasPrefix("/") else { throw WindowsHeroes.Failure.invalidRuntime }
                resources = URL(fileURLWithPath: custom, isDirectory: true)
            } else {
                guard let bundled = target.resources else { throw WindowsRuntime.Failure.unavailable }
                resources = bundled
            }
            let preparedRuntime = try await WindowsRuntimeDownload.prepare(from: resources, cacheRoot: runtimesRoot, progress: progress)
            let preparedHelper: URL?
            if title != .heroes {
                guard let bridge = target.bridgeResources ?? WindowsRuntime.bridgeResources else { throw WindowsRuntime.Failure.unavailable }
                preparedHelper = try WindowsBridge.install(from: bridge, cache: supportRoot.appendingPathComponent("Bridges"))
            } else { preparedHelper = nil }
            let preparedGraphics: URL?, preparedMetalWine: URL?
            if title.backend == .d3dMetal {
                guard let graphicsResources = target.graphicsResources ?? WindowsGraphics.resources else { throw WindowsRuntime.Failure.unavailable }
                let component = try await WindowsGraphics.prepare(from: graphicsResources,
                    cache: supportRoot.appendingPathComponent("Graphics"), progress: progress)
                preparedGraphics = component
                preparedMetalWine = try WindowsGraphics.wineOverlay(baseRuntime: preparedRuntime, graphics: component, resources: graphicsResources,
                    cacheRoot: runtimesRoot)
            } else { preparedGraphics = nil; preparedMetalWine = nil }
            // A cancelled component download must not let rollback initialize an
            // empty prefix with the base engine or bypass its display defaults.
            runtime = preparedRuntime; titleHelper = preparedHelper
            graphics = preparedGraphics; metalWineRoot = preparedMetalWine
            let ready = prefix.appendingPathComponent(".waypoint-ready-v1")
            let runtimeID = runtime!.lastPathComponent
            let previousRuntime = (try? String(contentsOf: ready, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let graphicsReady = prefix.appendingPathComponent(".waypoint-graphics-v1")
            let previousGraphics = try? String(contentsOf: graphicsReady, encoding: .utf8)
            let graphicsIdentity = metalWineRoot?.deletingLastPathComponent().lastPathComponent
            needsSetup = previousRuntime != runtimeID || (graphicsIdentity != nil && previousGraphics != graphicsIdentity)
            if needsSetup {
                // Stop a previous engine with its own protocol before updating
                // this prefix. The process checks above exclude a live game.
                if let previousRuntime, previousRuntime.range(of: "^heroes-[a-f0-9]{64}$", options: .regularExpression) != nil {
                    let server = runtime!.deletingLastPathComponent().appendingPathComponent(previousRuntime + "/wine/bin/wineserver")
                    let usableServer = FileManager.default.isExecutableFile(atPath: server.path) ? server : wineRoot.appendingPathComponent("bin/wineserver")
                    if FileManager.default.isExecutableFile(atPath: usableServer.path) {
                        // -k also returns 1 for a stale, unlocked server lock.
                        try? await ChildCommand.run(executable: usableServer, arguments: ["-k"], directory: prefix, environment: environment)
                        try await ChildCommand.run(executable: usableServer, arguments: ["-w"], directory: prefix, environment: environment, timeout: 15)
                    }
                }
                let registry = prefix.appendingPathComponent("user.reg")
                if !FileManager.default.fileExists(atPath: registry.path) {
                    try Data("WINE REGISTRY Version 2\n#arch=win64\n\n[Software\\\\Wine\\\\Mac Driver]\n\"RetinaMode\"=\"Y\"\n\n[Control Panel\\\\Desktop]\n\"LogPixels\"=dword:00000060\n".utf8)
                        .write(to: registry, options: .atomic)
                }
                try await ChildCommand.run(executable: wine, arguments: ["wineboot", "-u"], directory: prefix,
                                           environment: environment, timeout: 120)
            }
            wineReadyMarker = (ready, runtimeID + "\n")
            graphicsReadyMarker = graphicsIdentity.map { (graphicsReady, $0) }
        }
        let helper = try helperURL()
        try await WindowsLaunchOptions.prepare(wine: wine, helper: helper, prefix: prefix, environment: environment,
                                               title: title, usesTitleBridge: usesTitleBridge)
        bridgePrepared = true
        // HotS ships its Windows dependencies alongside the switcher. Keep
        // them in this private prefix rather than requiring a redistributable
        // installer or borrowing files from another launcher.
        let system = prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
        if let graphics {
            for name in ["dxgi", "d3d11", "d3d12", "atidxx64"] {
                let source = graphics.appendingPathComponent("wine/x86_64-windows/\(name).dll")
                let destination = system.appendingPathComponent("\(name).dll")
                let data = try Data(contentsOf: source)
                if (try? Data(contentsOf: destination)) != data { try data.write(to: destination, options: .atomic) }
            }
        }
        let support = root.appendingPathComponent(title.dependencyFolder, isDirectory: true)
        let dependencies = ["vcruntime140.dll", "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll",
                            "concrt140.dll", "vccorlib140.dll", "msvcr100.dll", "msvcp100.dll",
                            "ucrtbase.dll", "api-ms-win-crt-private-l1-1-0.dll", "d3dcompiler_47.dll", "d3dx11_42.dll"] + (title == .heroes ? [] : ["vcruntime140_1.dll"])
        for name in dependencies {
            let source = support.appendingPathComponent(name), destination = system.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            // Never overwrite Mach9's ARM64X Wine builtins (ucrtbase, vcruntime,
            // msvcp, d3dcompiler) with x86_64-only game copies: native ARM64
            // Wine system processes load from system32 too. Non-builtin game
            // DLLs are still copied and updated when patched.
            if let mach9Root,
               FileManager.default.fileExists(atPath: mach9Root.appendingPathComponent("lib/wine/aarch64-windows/" + name).path) {
                continue
            }
            let incoming = try Data(contentsOf: source, options: .mappedIfSafe)
            if (try? Data(contentsOf: destination, options: .mappedIfSafe)) == incoming { continue }
            let temporary = system.appendingPathComponent(".waypoint-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: temporary) }
            try FileManager.default.copyItem(at: source, to: temporary)
            guard rename(temporary.path, destination.path) == 0 else { throw WindowsHeroes.Failure.invalidRuntime }
        }
        // Wine normally links these folders to the host. Replace links, never
        // their destinations, before HotS can write a native game's settings.
        let users = prefix.appendingPathComponent("drive_c/users", isDirectory: true)
        let profiles = try FileManager.default.contentsOfDirectory(at: users, includingPropertiesForKeys: nil).filter {
            (try? FileManager.default.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType) == .typeDirectory
        }
        for user in profiles {
            for name in ["Documents", "My Documents", "Desktop", "Downloads", "Pictures", "Music", "Videos"] {
                let folder = user.appendingPathComponent(name, isDirectory: true)
                if (try? FileManager.default.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
                    try FileManager.default.removeItem(at: folder)
                }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let sentinel = folder.appendingPathComponent(".waypoint-local")
                if !FileManager.default.fileExists(atPath: sentinel.path) { try Data().write(to: sentinel) }
            }
        }
        let drive = prefix.appendingPathComponent("dosdevices/h:")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: drive.path) {
            guard attributes[.type] as? FileAttributeType == .typeSymbolicLink else { throw WindowsHeroes.Failure.invalidRuntime }
            try FileManager.default.removeItem(at: drive)
        }
        try FileManager.default.createSymbolicLink(at: drive, withDestinationURL: root)
        if needsSetup && title == .heroes {
            for user in profiles
            where user.lastPathComponent != "Public" {
                let variables = user.appendingPathComponent("Documents/Heroes of the Storm/Variables.txt")
                try FileManager.default.createDirectory(at: variables.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard !FileManager.default.fileExists(atPath: variables.path) else { continue }
                var settings = "displaymode=1\nwindowstate=3\nvsync=false\nframeratecap=0\nframeratecapGlue=60\n"
                if let display = target.display, display.width > 0, display.height > 0 {
                    settings += "width=\(display.width)\nheight=\(display.height)\nwindowwidth=\(display.width)\nwindowheight=\(display.height)\n"
                }
                try Data(settings.utf8).write(to: variables, options: .atomic)
            }
        }
        if title == .overwatch {
            for user in profiles where user.lastPathComponent != "Public" {
                try OverwatchSettings.seed(in: user.appendingPathComponent("Documents"), display: target.display)
            }
        }
        try await clear()
        if let graphicsReadyMarker { try Data(graphicsReadyMarker.contents.utf8).write(to: graphicsReadyMarker.file, options: .atomic) }
        try Data(wineReadyMarker.contents.utf8).write(to: wineReadyMarker.file, options: .atomic)
        if let mach9Root {
            Mach9Release.pruneEngines(in: runtimesRoot, keeping: mach9Root)
        } else if let runtime {
            let parent = runtime.deletingLastPathComponent()
            let runtimeID = runtime.lastPathComponent
            if let metalWineRoot { WindowsGraphics.pruneEngines(in: parent, keeping: metalWineRoot) }
            if let graphics { WindowsGraphics.pruneComponents(in: supportRoot.appendingPathComponent("Graphics"), keeping: graphics) }
            let activePaths = RunningProcesses.executables().map { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path }
            for candidate in (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [] {
                guard candidate.lastPathComponent != runtimeID,
                      candidate.lastPathComponent.range(of: "^(heroes-[a-f0-9]{64}|\\.heroes-[A-Fa-f0-9-]{36}|\\.retired-[A-Fa-f0-9-]{36})$", options: .regularExpression) != nil,
                      !activePaths.contains(where: { $0.hasPrefix(candidate.resolvingSymlinksInPath().path + "/") }) else { continue }
                try? FileManager.default.removeItem(at: candidate)
            }
        }
    }

    func launch(token: LoginToken, region: Region, locale: String?) async throws -> Int32 {
        guard isPrepared, !launched else { throw WindowsHeroes.Failure.busy }
        let helper = try helperURL()
        launched = true
        let root = URL(fileURLWithPath: target.install.installPath, isDirectory: true)
        guard WineProcesses.gameAndLaunchers(in: root, title: title, runtime: wineRoot).isEmpty else { throw WindowsHeroes.Failure.busy }
        do {
            try await WindowsLaunchOptions.write(token: token, region: region, locale: locale, wine: wine,
                helper: helper, prefix: prefix, environment: environment, launch: true, title: title,
                usesTitleBridge: usesTitleBridge)
        } catch {
            // CreateProcessW may already have succeeded before a timeout.
            // Reconcile the owned process before clearing its login ticket.
            if let pid = WineProcesses.gameCore(in: root, title: title, runtime: wineRoot).first { return pid }
            if !WineProcesses.gameAndLaunchers(in: root, title: title, runtime: wineRoot).isEmpty,
               let pid = await findCore(seconds: 20) { return pid }
            if let pid = WineProcesses.gameAndLaunchers(in: root, title: title, runtime: wineRoot).first { return pid }
            await rollback()
            throw error
        }
        if let pid = await findCore(seconds: 60) { return pid }
        // A cold Switcher can still be verifying files. Observe it until it
        // exits, then follow any Core it created; do not kill a healthy start.
        if let pid = WineProcesses.gameAndLaunchers(in: root, title: title, runtime: wineRoot).first { return pid }
        await rollback()
        throw WindowsHeroes.Failure.startup
    }

    public func gameExited() async -> [Int32] {
        if let cleanupTask { await cleanupTask.value; return [] }
        guard isPrepared else { lease.release(); globalLease.release(); return [] }
        let root = URL(fileURLWithPath: target.install.installPath, isDirectory: true)
        let survivors = WineProcesses.gameAndLaunchers(in: root, title: title, runtime: wineRoot)
        guard survivors.isEmpty else { return survivors }
        guard let helper = try? helperURL() else { lease.release(); globalLease.release(); return [] }
        let wine = wine, prefix = prefix, environment = environment, title = title, usesTitleBridge = usesTitleBridge
        let cleanup = Task.detached { try? await WindowsLaunchOptions.clear(wine: wine, helper: helper, prefix: prefix,
                                                                           environment: environment, title: title,
                                                                           usesTitleBridge: usesTitleBridge); return () }
        cleanupTask = cleanup
        await cleanup.value
        lease.release(); globalLease.release()
        return []
    }

    func preparationFailed() async {
        if isPrepared, prefixValidated { await rollback() }
        else { lease.release(); globalLease.release() }
    }

    func recoverExitCleanup() async {
        defer { lease.release(); globalLease.release() }
        guard title.isHostSupported(for: target.engine),
              WineProcesses.ownedGames(runtimeCache: supportRoot.appendingPathComponent("Runtimes")).isEmpty,
              (try? FileManager.default.attributesOfItem(atPath: prefix.path)[.type] as? FileAttributeType) == .typeDirectory else { return }
        if target.engine == .mach9 {
            guard let marker = try? String(contentsOf: prefix.appendingPathComponent(".waypoint-mach9-ready-v1"), encoding: .utf8),
                  let id = marker.split(whereSeparator: \.isNewline).first.map(String.init),
                  id.range(of: "^mach9-[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil else { return }
            let cached = supportRoot.appendingPathComponent("Runtimes/" + id)
            let expectedHash = target.mach9Release?.cacheDirectoryName == id
                ? target.mach9Release?.treeHash
                : Mach9Release.all.first(where: { $0.cacheDirectoryName == id })?.treeHash
            guard let expectedHash,
                  (try? Mach9Release.digest(cached)) == expectedHash,
                  FileManager.default.isExecutableFile(atPath: cached.appendingPathComponent("bin/wine").path),
                  let bridge = target.bridgeResources ?? WindowsRuntime.bridgeResources,
                  let installed = try? WindowsBridge.install(from: bridge, cache: supportRoot.appendingPathComponent("Bridges")) else { return }
            mach9Root = cached
            titleHelper = installed
            _ = await gameExited()
            return
        }
        guard let id = try? String(contentsOf: prefix.appendingPathComponent(".waypoint-ready-v1"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              id.range(of: "^heroes-[a-f0-9]{64}$", options: .regularExpression) != nil else { return }
        let cached = supportRoot.appendingPathComponent("Runtimes/" + id)
        guard FileManager.default.isExecutableFile(atPath: cached.appendingPathComponent("wine/bin/wine").path),
              FileManager.default.fileExists(atPath: cached.appendingPathComponent("waypoint-launch-options.exe").path) else { return }
        runtime = cached
        if title != .heroes {
            guard let bridge = target.bridgeResources ?? WindowsRuntime.bridgeResources,
                  let installed = try? WindowsBridge.install(from: bridge, cache: supportRoot.appendingPathComponent("Bridges")) else { return }
            titleHelper = installed
        }
        _ = await gameExited()
    }

    private func findCore(seconds: TimeInterval) async -> Int32? {
        let root = URL(fileURLWithPath: target.install.installPath, isDirectory: true), runtime = wineRoot, title = title
        return await Task.detached {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if let pid = WineProcesses.gameCore(in: root, title: title, runtime: runtime).first { return pid }
                try? await Task.sleep(for: .milliseconds(250))
            }
            return nil
        }.value
    }

    private func rollback() async {
        guard prefixValidated else { lease.release(); globalLease.release(); return }
        // This is exclusively Waypoint's own prefix, under its launch lease.
        // Never target a global wineserver or any existing Battle.net bottle.
        let root = URL(fileURLWithPath: target.install.installPath, isDirectory: true)
        let runtime = wineRoot, wine = wine, helper = try? helperURL(), prefix = prefix,
            environment = environment, title = title, usesTitleBridge = usesTitleBridge,
            shouldClear = target.engine != .mach9 || launched || (bridgePrepared && Mach9Runtime.hasSystemFiles(in: prefix))
        await Task.detached {
            let server = runtime.appendingPathComponent("bin/wineserver")
            try? await ChildCommand.run(executable: server, arguments: ["-k"], directory: prefix, environment: environment)
            try? await ChildCommand.run(executable: server, arguments: ["-w"], directory: prefix, environment: environment, timeout: 15)
            if shouldClear, let helper, FileManager.default.fileExists(atPath: prefix.appendingPathComponent("system.reg").path),
               WineProcesses.gameAndLaunchers(in: root, title: title, runtime: runtime).isEmpty {
                try? await WindowsLaunchOptions.clear(wine: wine, helper: helper, prefix: prefix,
                                                      environment: environment, title: title,
                                                      usesTitleBridge: usesTitleBridge)
            }
        }.value
        lease.release(); globalLease.release()
    }

    private func clear() async throws {
        try await WindowsLaunchOptions.clear(wine: wine, helper: try helperURL(), prefix: prefix,
                                             environment: environment, title: title,
                                             usesTitleBridge: usesTitleBridge)
    }

    private var usesTitleBridge: Bool { target.engine == .mach9 || title != .heroes }
    private var isPrepared: Bool { mach9Root != nil || runtime != nil }
    private var wineRoot: URL { mach9Root ?? metalWineRoot ?? runtime!.appendingPathComponent("wine", isDirectory: true) }
    private var wine: URL { wineRoot.appendingPathComponent("bin/wine") }
    private func helperURL() throws -> URL {
        if !usesTitleBridge, let runtime { return runtime.appendingPathComponent("waypoint-launch-options.exe") }
        guard let titleHelper else { throw WindowsRuntime.Failure.unavailable }
        return titleHelper
    }
    private var environment: [String: String] {
        if target.engine == .mach9 {
            return Mach9Runtime.environment(for: title, prefix: prefix, display: target.display)
        }
        return title.environment(prefix: prefix, wineRoot: wineRoot, display: target.display, graphics: graphics)
    }
}

final class PrefixLease: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32
    init(file: URL) throws {
        descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw WindowsHeroes.Failure.busy }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor); descriptor = -1
            throw WindowsHeroes.Failure.busy
        }
    }
    func release() { lock.withLock { if descriptor >= 0 { close(descriptor); descriptor = -1 } } }
    deinit { release() }
}
