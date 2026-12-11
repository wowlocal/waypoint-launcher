import Foundation
import Testing
import CryptoKit
@testable import WaypointCore

private struct Mach9ArchiveFixture: Sendable {
    let directory: URL
    let cache: URL
    let archive: URL
    let release: Mach9Release

    init(version: String = "9.9.9", wineScript: String = "#!/bin/sh\nexit 0\n",
         wineserverScript: String = "#!/bin/sh\nexit 0\n") async throws {
        let fm = FileManager.default
        directory = fm.temporaryDirectory.appendingPathComponent("mach9-fixture-" + UUID().uuidString)
        cache = directory.appendingPathComponent("Runtimes", isDirectory: true)
        archive = directory.appendingPathComponent("wine-v\(version)-macos-arm64.tar.xz")
        let source = directory.appendingPathComponent("src", isDirectory: true)
        let wine = source.appendingPathComponent("wine", isDirectory: true)
        let bin = wine.appendingPathComponent("bin", isDirectory: true)
        let lib = wine.appendingPathComponent("lib/wine/aarch64-windows", isDirectory: true)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: lib, withIntermediateDirectories: true)
        let wineBin = bin.appendingPathComponent("wine")
        let serverBin = bin.appendingPathComponent("wineserver")
        try Data(wineScript.utf8).write(to: wineBin)
        try Data(wineserverScript.utf8).write(to: serverBin)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wineBin.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: serverBin.path)
        try fm.createSymbolicLink(atPath: bin.appendingPathComponent("wine64").path, withDestinationPath: "wine")
        try Data("stub arm64x builtin".utf8).write(to: lib.appendingPathComponent("ntdll.dll"))
        try Data("stub arm64x ucrtbase".utf8).write(to: lib.appendingPathComponent("ucrtbase.dll"))
        let treeHash = try Mach9Release.digest(wine)
        try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                                   arguments: ["-cJf", archive.path, "-C", source.path, "wine"],
                                   directory: source, environment: ["PATH": "/usr/bin:/bin", "COPYFILE_DISABLE": "1"], timeout: 60)
        let bytes = Int64(try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let archiveHash = try WindowsRuntime.sha256(archive)
        release = Mach9Release(
            version: version,
            minimumOS: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0),
            url: URL(string: "https://github.com/athei/mach9/releases/download/v\(version)/wine-v\(version)-macos-arm64.tar.xz")!,
            bytes: bytes,
            archiveHash: archiveHash,
            treeHash: treeHash
        )
    }

    func copiedArchive() throws -> URL {
        let copy = directory.appendingPathComponent(UUID().uuidString + ".tar.xz")
        try FileManager.default.copyItem(at: archive, to: copy)
        return copy
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private actor Mach9FetchCounter {
    var calls = 0
    func increment() { calls += 1 }
}

@Test func mach9ReleaseSelectionMatchesHostArchitectureAndOSFloor() {
    let os15 = OperatingSystemVersion(majorVersion: 15, minorVersion: 4, patchVersion: 0)
    let os26_3 = OperatingSystemVersion(majorVersion: 26, minorVersion: 3, patchVersion: 9)
    let os26_4 = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)
    let os26_5 = OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0)
    let os27_0 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    let os27_1 = OperatingSystemVersion(majorVersion: 27, minorVersion: 1, patchVersion: 0)

    #expect(Mach9Release.forHost(osVersion: os26_4, isArm64: false) == nil)
    #expect(Mach9Release.forHost(osVersion: os27_0, isArm64: false) == nil)
    #expect(Mach9Release.forHost(osVersion: os15, isArm64: true) == nil)
    #expect(Mach9Release.forHost(osVersion: os26_3, isArm64: true) == nil)
    #expect(Mach9Release.forHost(osVersion: os26_4, isArm64: true) == .v0_4_0)
    #expect(Mach9Release.forHost(osVersion: os26_5, isArm64: true) == .v0_4_0)
    #expect(Mach9Release.forHost(osVersion: os27_0, isArm64: true) == .v0_7_0)
    #expect(Mach9Release.forHost(osVersion: os27_1, isArm64: true) == .v0_7_0)
}

@Test func pinnedMach9ReleasesHaveValidImmutableMetadata() {
    #expect(!Mach9Release.all.isEmpty)
    for release in Mach9Release.all {
        #expect(release.url.scheme == "https")
        #expect(release.url.host == "github.com")
        #expect(release.url.path.hasPrefix("/athei/mach9/releases/download/v\(release.version)/"))
        #expect(release.bytes > 0)
        #expect(release.archiveHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil)
        #expect(release.treeHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil)
    }
}

@Test func windowsEnginePreferencesPersistOverridesAndFallBackWhenUnavailable() {
    let suite = "mach9-prefs-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }

    var prefs = WindowsEnginePreferences.load(from: defaults)
    #expect(prefs.defaultEngine == .wine)
    #expect(prefs.overrides.isEmpty)
    #expect(prefs.preferred(for: .diabloIV) == .wine)

    prefs.set(.mach9, for: .diabloIV)
    prefs.save(to: defaults)
    let reloaded = WindowsEnginePreferences.load(from: defaults)
    #expect(reloaded.preferred(for: .diabloIV) == .mach9)
    #expect(reloaded.preferred(for: .heroes) == .wine)

    // When preferred engine is unavailable, resolve to the available fallback.
    #expect(reloaded.resolved(for: .diabloIV, available: { $0 == .wine }) == .wine)
    #expect(reloaded.resolved(for: .heroes, available: { $0 == .mach9 }) == .mach9)
    #expect(reloaded.resolved(for: .diabloIV, available: { _ in false }) == nil)
    #expect(reloaded.resolved(for: .diabloIV, available: { _ in true }) == .mach9)

    // Explicit per-title choices stay distinct from the global default so
    // toggling the global default never undoes a game's selection.
    var updated = reloaded
    #expect(updated.explicitOverride(for: .diabloIV) == .mach9)
    updated.setDefault(.mach9)
    #expect(updated.explicitOverride(for: .diabloIV) == .mach9)
    #expect(updated.preferred(for: .heroes) == .mach9)
    updated.set(.wine, for: .heroes)
    #expect(updated.explicitOverride(for: .heroes) == .wine)
    updated.setDefault(.wine)
    #expect(updated.explicitOverride(for: .diabloIV) == .mach9)
    #expect(updated.preferred(for: .diabloIV) == .mach9)
    #expect(updated.explicitOverride(for: .heroes) == .wine)

    // Passing `nil` returns titles to following the global default and clears UserDefaults.
    updated.set(nil, for: .diabloIV)
    updated.set(nil, for: .heroes)
    #expect(updated.overrides.isEmpty)
    updated.save(to: defaults)
    #expect(defaults.object(forKey: WindowsEnginePreferences.defaultsKey) == nil)

    // Backward-compatible decoding when older persisted preferences lack `sticky`.
    let legacyJSON = Data(#"{"defaultEngine":"wine","overrides":{"fenris":"mach9"}}"#.utf8)
    let decodedLegacy = try! JSONDecoder().decode(WindowsEnginePreferences.self, from: legacyJSON)
    #expect(decodedLegacy.explicitOverride(for: .diabloIV) == .mach9)
    #expect(decodedLegacy.sticky.isEmpty)

    // Recording a launch on a sole-available or fallback engine preserves that
    // working prefix across future OS/Rosetta availability changes.
    var stickyPrefs = WindowsEnginePreferences()
    stickyPrefs.recordLaunch(.mach9, for: .diabloII)
    #expect(stickyPrefs.stickyEngine(for: .diabloII) == .mach9)
    // After macOS 26.4 -> 26.5 upgrade where Wine also becomes available, Mach9 stays active.
    #expect(stickyPrefs.resolved(for: .diabloII, available: { _ in true }) == .mach9)
    stickyPrefs.save(to: defaults)
    let reloadedSticky = WindowsEnginePreferences.load(from: defaults)
    #expect(reloadedSticky.stickyEngine(for: .diabloII) == .mach9)
    // Explicit user choice (including Default) clears sticky.
    var cleared = reloadedSticky
    cleared.set(nil, for: .diabloII)
    #expect(cleared.stickyEngine(for: .diabloII) == nil)
    #expect(cleared.resolved(for: .diabloII, available: { _ in true }) == .wine)

    // One-off Wine fallback when Mach9 is the default also stays sticky until changed.
    var fallbackPrefs = WindowsEnginePreferences(defaultEngine: .mach9)
    fallbackPrefs.recordLaunch(.wine, for: .heroes)
    #expect(fallbackPrefs.stickyEngine(for: .heroes) == .wine)
    #expect(fallbackPrefs.resolved(for: .heroes, available: { _ in true }) == .wine)
    fallbackPrefs.clearSticky(for: .heroes)
    #expect(fallbackPrefs.resolved(for: .heroes, available: { _ in true }) == .mach9)
}

@Test func mach9FallbackRejectsURLAndTaskCancellationAndBusy() async {
    #expect(!WindowsRuntime.canFallbackToWine(after: CancellationError()))
    #expect(!WindowsRuntime.canFallbackToWine(after: URLError(.cancelled)))
    #expect(!WindowsRuntime.canFallbackToWine(after: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
    #expect(!WindowsRuntime.canFallbackToWine(after: WindowsRuntime.Failure.busy))
    #expect(WindowsRuntime.canFallbackToWine(after: URLError(.notConnectedToInternet)))
    #expect(WindowsRuntime.canFallbackToWine(after: WindowsRuntime.Failure.invalidRuntime))

    let cancelledResult = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return WindowsRuntime.canFallbackToWine(after: URLError(.notConnectedToInternet))
    }.value
    #expect(!cancelledResult)
}

@Test func mach9PrepareAuthenticatesCachesOfflineRepairsDamageAndNeverFollowsSymlinks() async throws {
    let fm = FileManager.default
    let fixture = try await Mach9ArchiveFixture()
    defer { fixture.remove() }

    // Corrupt archive with identical size must be rejected before extraction.
    let badArchive = fixture.directory.appendingPathComponent("corrupt.tar.xz")
    var corrupted = try Data(contentsOf: fixture.archive)
    corrupted[0] ^= 0x80
    try corrupted.write(to: badArchive)
    await #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try await fixture.release.prepare(in: fixture.cache, fetch: { _, _ in
            let copy = fixture.directory.appendingPathComponent(UUID().uuidString + ".tar.xz")
            try FileManager.default.copyItem(at: badArchive, to: copy)
            return copy
        })
    }
    #expect((try? fm.contentsOfDirectory(atPath: fixture.cache.path))?.isEmpty != false)

    // Wrong tree hash must fail after extraction and leave no staging leftovers.
    var wrongTree = fixture.release
    wrongTree = Mach9Release(version: wrongTree.version, minimumOS: wrongTree.minimumOS, url: wrongTree.url,
                             bytes: wrongTree.bytes, archiveHash: wrongTree.archiveHash,
                             treeHash: String(repeating: "0", count: 64))
    await #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try await wrongTree.prepare(in: fixture.cache, fetch: { _, _ in try fixture.copiedArchive() })
    }
    #expect((try? fm.contentsOfDirectory(atPath: fixture.cache.path))?.isEmpty != false)

    // Valid archive installs, excludes from backup, and reuses cache offline.
    let counter = Mach9FetchCounter()
    let fetch: Mach9Release.Fetch = { _, _ in await counter.increment(); return try fixture.copiedArchive() }
    let installed = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(installed.lastPathComponent == "mach9-9.9.9")
    #expect(try installed.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(await counter.calls == 1)

    let offline = try await fixture.release.prepare(in: fixture.cache, fetch: { _, _ in
        Issue.record("A verified Mach9 cache must not trigger a network download")
        throw URLError(.notConnectedToInternet)
    })
    #expect(offline == installed)

    // Abandoned staging directories are swept on next prepare.
    let leftover = fixture.cache.appendingPathComponent(".mach9-extract-" + UUID().uuidString)
    try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(!fm.fileExists(atPath: leftover.path))
    #expect(await counter.calls == 1)

    // 1. Modified regular file triggers repair.
    try Data("tampered".utf8).write(to: installed.appendingPathComponent("bin/wine"))
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 2)
    #expect(try String(contentsOf: installed.appendingPathComponent("bin/wine"), encoding: .utf8).contains("exit 0"))

    // 2. Modified POSIX mode triggers repair.
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: installed.appendingPathComponent("bin/wine").path)
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 3)
    #expect(fm.isExecutableFile(atPath: installed.appendingPathComponent("bin/wine").path))

    // 3. Modified symlink target triggers repair.
    try fm.removeItem(at: installed.appendingPathComponent("bin/wine64"))
    try fm.createSymbolicLink(atPath: installed.appendingPathComponent("bin/wine64").path, withDestinationPath: "wineserver")
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 4)
    #expect(try fm.destinationOfSymbolicLink(atPath: installed.appendingPathComponent("bin/wine64").path) == "wine")

    // 4. Unexpected extra file triggers repair.
    let rogue = installed.appendingPathComponent("bin/extra.dylib")
    try Data("rogue".utf8).write(to: rogue)
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 5)
    #expect(!fm.fileExists(atPath: rogue.path))

    // 5. Destination replaced by symlink to an outside directory is replaced without harming the target.
    let outside = fixture.directory.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: true)
    let sentinel = outside.appendingPathComponent("keep.txt")
    try Data("do not touch".utf8).write(to: sentinel)
    try fm.removeItem(at: installed)
    try fm.createSymbolicLink(at: installed, withDestinationURL: outside)
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 6)
    #expect(try Data(contentsOf: sentinel) == Data("do not touch".utf8))
    #expect((try fm.attributesOfItem(atPath: installed.path)[.type] as? FileAttributeType) == .typeDirectory)

    // 6. Destination replaced by a dangling symlink is replaced cleanly.
    try fm.removeItem(at: installed)
    try fm.createSymbolicLink(atPath: installed.path, withDestinationPath: "/nonexistent/mach9-target")
    _ = try await fixture.release.prepare(in: fixture.cache, fetch: fetch)
    #expect(await counter.calls == 7)
    #expect((try fm.attributesOfItem(atPath: installed.path)[.type] as? FileAttributeType) == .typeDirectory)
}

@Test func mach9PruneEnginesRemovesOldMach9VersionsWithoutTouchingOtherRuntimes() throws {
    let fm = FileManager.default
    let cache = fm.temporaryDirectory.appendingPathComponent("mach9-prune-" + UUID().uuidString)
    defer { try? fm.removeItem(at: cache) }
    let current = cache.appendingPathComponent("mach9-0.7.0", isDirectory: true)
    let old = cache.appendingPathComponent("mach9-0.4.0", isDirectory: true)
    let temp = cache.appendingPathComponent(".mach9-extract-" + UUID().uuidString, isDirectory: true)
    let wine = cache.appendingPathComponent("heroes-" + String(repeating: "a", count: 64), isDirectory: true)
    for dir in [current, old, temp, wine] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }

    Mach9Release.pruneEngines(in: cache, keeping: current)
    #expect(fm.fileExists(atPath: current.path))
    #expect(!fm.fileExists(atPath: old.path))
    #expect(!fm.fileExists(atPath: temp.path))
    #expect(fm.fileExists(atPath: wine.path))
}

@Test func mach9ResetIncompleteSetupRemovesTimestampOnlyWhenSystemFilesAreMissing() throws {
    let fm = FileManager.default
    let prefix = fm.temporaryDirectory.appendingPathComponent("mach9-setup-" + UUID().uuidString)
    defer { try? fm.removeItem(at: prefix) }
    try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
    let timestamp = prefix.appendingPathComponent(".update-timestamp")
    let userReg = prefix.appendingPathComponent("user.reg")
    try Data("12345\n".utf8).write(to: timestamp)
    try Data("WINE REGISTRY Version 2\n".utf8).write(to: userReg)

    // Missing required system files -> resets .update-timestamp, preserves user.reg.
    #expect(try Mach9Runtime.resetIncompleteSetup(in: prefix) == false)
    #expect(!fm.fileExists(atPath: timestamp.path))
    #expect(fm.fileExists(atPath: userReg.path))

    // Zero-byte ntdll.dll is still incomplete.
    let sys32 = prefix.appendingPathComponent("drive_c/windows/system32", isDirectory: true)
    let syswow = prefix.appendingPathComponent("drive_c/windows/syswow64", isDirectory: true)
    try fm.createDirectory(at: sys32, withIntermediateDirectories: true)
    try fm.createDirectory(at: syswow, withIntermediateDirectories: true)
    try Data("12345\n".utf8).write(to: timestamp)
    for path in ["drive_c/windows/system32/reg.exe", "drive_c/windows/system32/kernel32.dll",
                 "drive_c/windows/syswow64/ntdll.dll", "drive_c/windows/syswow64/kernel32.dll"] {
        try Data("ok".utf8).write(to: prefix.appendingPathComponent(path))
    }
    try Data().write(to: prefix.appendingPathComponent("drive_c/windows/system32/ntdll.dll"))
    #expect(try Mach9Runtime.resetIncompleteSetup(in: prefix) == false)
    #expect(!fm.fileExists(atPath: timestamp.path))

    // Once all required system files are non-empty, setup is complete and timestamp stays.
    try Data("ok".utf8).write(to: prefix.appendingPathComponent("drive_c/windows/system32/ntdll.dll"))
    try Data("12345\n".utf8).write(to: timestamp)
    #expect(try Mach9Runtime.resetIncompleteSetup(in: prefix) == true)
    #expect(fm.fileExists(atPath: timestamp.path))

    // Symlinked .update-timestamp when incomplete must be rejected without following link.
    try fm.removeItem(at: prefix.appendingPathComponent("drive_c/windows/system32/ntdll.dll"))
    let outside = prefix.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: outside) }
    try Data("preserve".utf8).write(to: outside)
    try fm.removeItem(at: timestamp)
    try fm.createSymbolicLink(at: timestamp, withDestinationURL: outside)
    #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try Mach9Runtime.resetIncompleteSetup(in: prefix)
    }
    #expect(try Data(contentsOf: outside) == Data("preserve".utf8))
}

@Test func mach9DigestRejectsMissingRootAndSpecialFiles() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("mach9-digest-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try Mach9Release.digest(root.appendingPathComponent("missing"))
    }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let fifo = root.appendingPathComponent("pipe")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try Mach9Release.digest(root)
    }
}

@Test func wineProcessesIdentifiesMach9AndWineLoaderPaths() {
    let cache = URL(fileURLWithPath: "/private/tmp/Support/Runtimes", isDirectory: true)
    #expect(WineProcesses.engine(
        forExecutablePath: "/private/tmp/Support/Runtimes/mach9-0.7.0/lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine",
        runtimeCache: cache) == .mach9)
    #expect(WineProcesses.engine(
        forExecutablePath: "/private/tmp/Support/Runtimes/heroes-\(String(repeating: "a", count: 64))/wine/bin/wine",
        runtimeCache: cache) == .wine)
    #expect(WineProcesses.engine(
        forExecutablePath: "/private/tmp/Support/Runtimes/d3dmetal-\(String(repeating: "b", count: 64))/wine/bin/wine",
        runtimeCache: cache) == .wine)
    #expect(WineProcesses.engine(
        forExecutablePath: "/private/tmp/Support/Runtimes/metal-\(String(repeating: "b", count: 64))/wine/bin/wine",
        runtimeCache: cache) == nil)
    #expect(WineProcesses.engine(
        forExecutablePath: "/usr/local/bin/wine",
        runtimeCache: cache) == nil)
    #expect(WineProcesses.engine(
        forExecutablePath: "/private/tmp/Support/Runtimes/mach9-0.7.0/bin/wineserver",
        runtimeCache: cache) == nil)
}

@Test func mach9EnvironmentScrubsConflictingVarsAndBuildsTitleCompatDB() {
    let prefix = URL(fileURLWithPath: "/private/test/prefix-mach9-v1")
    let display = WindowsDisplay(width: 3456, height: 2234, framesPerSecond: 120)
    let hostileBase: [String: String] = [
        "HOME": "/Users/tester",
        "USER": "tester",
        "LANG": "en_US.UTF-8",
        "LC_CTYPE": "UTF-8",
        "WINEDLLOVERRIDES": "d3d12=n,b",
        "WINE_LARGE_ADDRESS_AWARE": "1",
        "WINE_COMPATDB_FILE": "/tmp/evil.txt",
        "WINE_PROF_SERVICE": "1",
        "WINE_COMPATDB_APP_PID": "999",
        "DYLD_LIBRARY_PATH": "/tmp/hijack",
        "VK_DRIVER_FILES": "/tmp/icd.json",
        "MESA_LOADER_DRIVER_OVERRIDE": "swrast",
        "VKD3D_CONFIG": "nodxr",
        "FEX_HARDWARE_TSO": "1",
        "MTL_HUD_ENABLED": "1",
        "ROSETTA_ADVERTISE_AVX": "1",
        "CX_APPLEGPTK_LIBD3DSHARED_PATH": "/tmp/libd3dshared.dylib",
        "D3DM_ENABLE_METALFX": "1",
        "WINEDLLPATH": "/tmp/dlls",
        "WINELOADER": "/tmp/wine"
    ]

    for title in WindowsTitle.allCases {
        let env = Mach9Runtime.environment(for: title, prefix: prefix, display: display, inherited: hostileBase)
        #expect(env["HOME"] == "/Users/tester")
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["LC_CTYPE"] == "UTF-8")
        #expect(env["WINEPREFIX"] == prefix.path)
        #expect(env["WINEMSYNC"] == "1")
        #expect(env["WINEDEBUG"] == "-all")
        #expect(env["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")
        for forbidden in ["WINEDLLOVERRIDES", "WINE_LARGE_ADDRESS_AWARE", "WINE_COMPATDB_FILE",
                          "WINE_PROF_SERVICE", "WINE_COMPATDB_APP_PID", "DYLD_LIBRARY_PATH",
                          "VK_DRIVER_FILES", "MESA_LOADER_DRIVER_OVERRIDE", "VKD3D_CONFIG",
                          "FEX_HARDWARE_TSO", "MTL_HUD_ENABLED", "ROSETTA_ADVERTISE_AVX",
                          "CX_APPLEGPTK_LIBD3DSHARED_PATH", "D3DM_ENABLE_METALFX", "WINEDLLPATH", "WINELOADER"] {
            #expect(env[forbidden] == nil, "Expected \(forbidden) to be scrubbed")
        }
        #expect(env["WINE_COMPATDB"]?.contains("exe=*;dll_overrides=winemenubuilder.exe=") == true)
    }

    let heroDB = Mach9Runtime.compatDB(for: .heroes, display: display)
    #expect(heroDB.contains("exe=HeroesOfTheStorm_x64.exe;env=DXMT_CONFIG=dxgi.customVendorId=1002%3Bdxgi.customDeviceId=6810%3Bd3d11.preferredMaxFrameRate=120%3B"))
    #expect(Mach9Runtime.compatDB(for: .overwatch, display: display).contains("exe=Overwatch.exe;dll_overrides=d3d12,d3d12core,nvapi64,nvngx="))
    #expect(Mach9Runtime.compatDB(for: .diabloII, display: display).contains("exe=D2R.exe;dll_overrides=nvapi64,nvngx="))
    #expect(Mach9Runtime.compatDB(for: .diabloIV, display: display).contains("exe=Diablo IV.exe;dll_overrides=nvapi64,nvngx="))
}

@Test func windowsTitleEnginePropertiesAndHeroesBridgeFrame() throws {
    for title in WindowsTitle.allCases {
        #expect(!title.usesAppleGraphics(for: .mach9))
        #expect(title.backendDescription(for: .mach9).contains("Mach9"))
        #expect(!title.product.displayName(on: .windows).contains("Mach9"))
    }
    #expect(WindowsTitle.diabloIV.usesAppleGraphics(for: .wine))
    #expect(!WindowsTitle.heroes.usesAppleGraphics(for: .wine))
    #expect(WindowsTitle.diabloIV.backendDescription(for: .mach9) == "Runs with Mach9 and vkd3d-proton.")
    #expect(WindowsTitle.heroes.backendDescription(for: .mach9) == "Runs with Mach9 and DXMT.")

    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent("mach9-title-bridge-" + UUID().uuidString)
    defer { try? fm.removeItem(at: temp) }
    let fullBridge = temp.appendingPathComponent("FullBridge", isDirectory: true)
    let legacyBridge = temp.appendingPathComponent("LegacyBridge", isDirectory: true)
    try fm.createDirectory(at: fullBridge, withIntermediateDirectories: true)
    try fm.createDirectory(at: legacyBridge, withIntermediateDirectories: true)
    let hash = String(repeating: "a", count: 64)
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": hash, "titles": ["hero", "pro", "osi", "fenris"]])
        .write(to: fullBridge.appendingPathComponent("manifest.json"))
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": hash])
        .write(to: legacyBridge.appendingPathComponent("manifest.json"))

    // Legacy schema 2 bridges support pro/osi/fenris, never hero.
    #expect(WindowsBridge.supportedTitles(in: legacyBridge) == ["pro", "osi", "fenris"])
    #expect(!WindowsBridge.supports(.heroes, in: legacyBridge))
    #expect(WindowsBridge.supports(.diabloIV, in: legacyBridge))
    #expect(WindowsBridge.supports(.heroes, in: fullBridge))

    // Missing Wine resources must report unavailable in this build on arm64,
    // and Apple silicon requirement on x86_64.
    #if arch(arm64)
    #expect(WindowsTitle.diabloIV.unavailableReason(for: .wine, windowsResources: nil, bridgeResources: fullBridge, graphicsResources: nil) == "Unavailable in this build")
    #else
    #expect(WindowsTitle.diabloIV.unavailableReason(for: .wine, windowsResources: nil, bridgeResources: fullBridge, graphicsResources: nil) == "Requires Apple silicon")
    #endif
    if Mach9Runtime.isHostSupported {
        // Mach9 availability depends on host + bridge capability, never on Wine or Apple D3DMetal resources.
        #expect(WindowsTitle.diabloIV.isAvailable(for: .mach9, windowsResources: nil, bridgeResources: legacyBridge, graphicsResources: nil))
        #expect(!WindowsTitle.heroes.isAvailable(for: .mach9, windowsResources: nil, bridgeResources: legacyBridge, graphicsResources: nil))
        #expect(WindowsTitle.heroes.isAvailable(for: .mach9, windowsResources: nil, bridgeResources: fullBridge, graphicsResources: nil))
        #expect(!WindowsTitle.diabloIV.isAvailable(for: .mach9, windowsResources: fullBridge, bridgeResources: nil, graphicsResources: fullBridge))
        #expect(WindowsTitle.diabloIV.unavailableReason(for: .mach9, windowsResources: nil, bridgeResources: nil, graphicsResources: nil) == "Unavailable in this build")
        #expect(WindowsTitle.diabloIV.unavailableReason(for: .mach9, windowsResources: nil, bridgeResources: fullBridge, graphicsResources: nil) == nil)
    } else {
        #expect(!WindowsTitle.diabloIV.isAvailable(for: .mach9, windowsResources: nil, bridgeResources: fullBridge, graphicsResources: nil))
    }

    // Capabilities snapshot resolves choices cleanly without touching the live host.
    let os26_4 = OperatingSystemVersion(majorVersion: 26, minorVersion: 4, patchVersion: 0)
    let os27_0 = OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)
    let dualCaps = WindowsRuntimeCapabilities(windowsResources: temp, bridgeResources: fullBridge,
                                              bridgeTitles: ["hero", "pro", "osi", "fenris"],
                                              graphicsResources: temp, rosettaInstalled: true,
                                              osVersion: os27_0, isArm64: true)
    #expect(dualCaps.offersChoice(for: .diabloIV))
    #expect(dualCaps.offersChoice(for: .heroes))
    #expect(dualCaps.offersAnyChoice)

    let bridgeOnlyCaps = WindowsRuntimeCapabilities(windowsResources: nil, bridgeResources: legacyBridge,
                                                    bridgeTitles: ["pro", "osi", "fenris"],
                                                    graphicsResources: nil, rosettaInstalled: true,
                                                    osVersion: os27_0, isArm64: true)
    #expect(!bridgeOnlyCaps.offersAnyChoice)
    #expect(!bridgeOnlyCaps.isAvailable(.heroes, for: .mach9))
    #expect(bridgeOnlyCaps.effectiveEngine(for: .diabloIV, preferences: WindowsEnginePreferences()) == .mach9)

    let macOS26_4Caps = WindowsRuntimeCapabilities(windowsResources: temp, bridgeResources: fullBridge,
                                                   bridgeTitles: ["hero", "pro", "osi", "fenris"],
                                                   graphicsResources: temp, rosettaInstalled: true,
                                                   osVersion: os26_4, isArm64: true)
    // On macOS 26.4, HotS has both Wine (15+) and Mach9 (26.4+), while Diablo IV has only Mach9 (Wine needs 26.5+).
    #expect(macOS26_4Caps.offersChoice(for: .heroes))
    #expect(!macOS26_4Caps.offersChoice(for: .diabloIV))
    #expect(macOS26_4Caps.effectiveEngine(for: .diabloIV, preferences: WindowsEnginePreferences()) == .mach9)

    // Heroes uses WAYPOINT-WINDOWS-2 when running under Mach9, while keeping legacy bytes for Wine.
    let token = try #require(LoginToken("US-0123456789abcdef0123456789abcdef-1"))
    let legacy = try WindowsLaunchOptions.frame(token: token, region: .eu, locale: "enUS", launch: true, title: .heroes)
    #expect(String(decoding: legacy, as: UTF8.self) == "WAYPOINT-HERO-LAUNCH-1\n\(token.value)\nEU\nenUS\n")
    let mach9Frame = try WindowsLaunchOptions.frame(token: token, region: .eu, locale: "enUS", launch: true, title: .heroes, usesTitleBridge: true)
    #expect(String(decoding: mach9Frame, as: UTF8.self) == "WAYPOINT-WINDOWS-2\nhero\nlaunch\n\(token.value)\nEU\nenUS\n")
}

@Test(.enabled(if: Mach9Runtime.isHostSupported))
func gameLauncherPlanForMach9DoesNotRequireWineResources() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("waypoint-mach9-plan-" + UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data("MZ d4".utf8).write(to: dir.appendingPathComponent("Diablo IV.exe"))
    let game = GameCatalog.game(for: ProductInstall(uid: "fenris", productCode: "fenris", installPath: dir.path,
                                                    region: "eu", textLanguage: "enUS", tagString: "Windows EU enUS",
                                                    platform: .windows))
    #expect(throws: WindowsRuntime.Failure.unavailable) {
        _ = try GameLauncher.plan(for: game, windowsEngine: .mach9, windowsResources: nil, windowsBridge: nil, windowsGraphics: nil)
    }
    let bridge = dir.appendingPathComponent("WindowsBridge", isDirectory: true)
    try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": String(repeating: "a", count: 64)])
        .write(to: bridge.appendingPathComponent("manifest.json"))
    let plan = try GameLauncher.plan(for: game, windowsEngine: .mach9, windowsResources: nil, windowsBridge: bridge, windowsGraphics: nil)
    #expect(plan.isWindows)
    #expect(plan.windows?.engine == .mach9)
    #expect(plan.windows?.resources == nil)
    #expect(plan.windows?.bridgeResources == bridge)
    #expect(plan.executable.lastPathComponent == "wine")
    #expect(plan.arguments.count == 1)
    #expect(plan.arguments[0] == bridge.appendingPathComponent("waypoint-launch-options.exe").path)

    // Legacy bridge without hero in `titles` rejects HotS on Mach9 cleanly.
    let heroDir = dir.appendingPathComponent("Heroes", isDirectory: true)
    try fm.createDirectory(at: heroDir.appendingPathComponent("Support64"), withIntermediateDirectories: true)
    try Data("MZ switcher".utf8).write(to: heroDir.appendingPathComponent("Support64/HeroesSwitcher_x64.exe"))
    let heroes = GameCatalog.game(for: ProductInstall(uid: "heroes", productCode: "hero", installPath: heroDir.path,
                                                      region: "eu", textLanguage: "enUS", tagString: "Windows EU enUS",
                                                      platform: .windows))
    #expect(throws: WindowsRuntime.Failure.unavailable) {
        _ = try GameLauncher.plan(for: heroes, windowsEngine: .mach9, windowsResources: nil, windowsBridge: bridge, windowsGraphics: nil)
    }
}

@Test(.enabled(if: Mach9Runtime.isHostSupported))
func mach9SessionIsolatesPrefixPreservesARM64XBuiltinsAndRecoversCleanly() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("mach9-session-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }

    // Create a synthetic Mach9 runtime whose fake `wine` script handles `wineboot -u`
    // and bridge commands (`prepare`, `clear`) while verifying env hygiene.
    let envLog = root.appendingPathComponent("env.log")
    let clearLog = root.appendingPathComponent("clear.log")
    let wineScript = """
    #!/bin/sh
    set -e
    if [ -n "$WINEDLLOVERRIDES" ]; then echo "LEAKED_WINEDLLOVERRIDES" >&2; exit 99; fi
    if [ -z "$WINE_COMPATDB" ]; then echo "MISSING_COMPATDB" >&2; exit 98; fi
    printf '%s\\n' "$WINE_COMPATDB" > "\(envLog.path)"
    if [ "$1" = "wineboot" ]; then
      mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/drive_c/windows/syswow64" "$WINEPREFIX/drive_c/users/tester" "$WINEPREFIX/dosdevices"
      printf 'ARM64X-BUILTIN-UCRTBASE' > "$WINEPREFIX/drive_c/windows/system32/ucrtbase.dll"
      for f in drive_c/windows/system32/reg.exe drive_c/windows/system32/ntdll.dll drive_c/windows/system32/kernel32.dll drive_c/windows/syswow64/ntdll.dll drive_c/windows/syswow64/kernel32.dll; do
        printf 'stub' > "$WINEPREFIX/$f"
      done
      ln -sfn "\(root.appendingPathComponent("host-docs").path)" "$WINEPREFIX/drive_c/users/tester/Documents"
      printf 'WINE REGISTRY Version 2\\n' > "$WINEPREFIX/system.reg"
      printf '1\\n' > "$WINEPREFIX/.update-timestamp"
      exit 0
    fi
    IFS= read -r header || exit 2
    IFS= read -r title || exit 2
    IFS= read -r verb || exit 2
    if [ "$header" = "WAYPOINT-WINDOWS-2" ] && [ "$title" = "fenris" ] && [ "$verb" = "prepare" ]; then
      printf 'ok\\n'
      exit 87
    fi
    if [ "$header" = "WAYPOINT-WINDOWS-2" ] && [ "$title" = "fenris" ] && [ "$verb" = "clear" ]; then
      printf 'cleared\\n' >> "\(clearLog.path)"
      printf 'ok\\n'
      exit 87
    fi
    exit 3
    """
    let fixture = try await Mach9ArchiveFixture(version: "0.7.0", wineScript: wineScript)
    defer { fixture.remove() }

    // Create host docs target to ensure symlink isolation never touches host files.
    let hostDocs = root.appendingPathComponent("host-docs", isDirectory: true)
    try fm.createDirectory(at: hostDocs, withIntermediateDirectories: true)
    let hostNote = hostDocs.appendingPathComponent("personal.txt")
    try Data("host data".utf8).write(to: hostNote)

    // Create synthetic bridge bundle.
    let bridge = root.appendingPathComponent("WindowsBridge", isDirectory: true)
    try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
    let helperBytes = Data("MZ synthetic bridge".utf8)
    let helperHash = SHA256.hash(data: helperBytes).map { String(format: "%02x", $0) }.joined()
    try helperBytes.write(to: bridge.appendingPathComponent("waypoint-launch-options.exe"))
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": helperHash, "titles": ["hero", "pro", "osi", "fenris"]])
        .write(to: bridge.appendingPathComponent("manifest.json"))

    // Create synthetic Diablo IV install with both a colliding CRT DLL and a missing one.
    let gameDir = root.appendingPathComponent("Diablo IV (Windows)", isDirectory: true)
    try fm.createDirectory(at: gameDir, withIntermediateDirectories: true)
    try Data("MZ d4".utf8).write(to: gameDir.appendingPathComponent("Diablo IV.exe"))
    try Data("X64-GAME-UCRTBASE".utf8).write(to: gameDir.appendingPathComponent("ucrtbase.dll"))
    try Data("X64-GAME-MSVCR100".utf8).write(to: gameDir.appendingPathComponent("msvcr100.dll"))

    let install = ProductInstall(uid: "fenris", productCode: "fenris", installPath: gameDir.path,
                                 region: "eu", textLanguage: "enUS", platform: .windows)
    let support = root.appendingPathComponent("Support", isDirectory: true)
    let target = WindowsLaunchTarget(install: install, resources: nil, display: nil,
                                     bridgeResources: bridge, graphicsResources: nil,
                                     engine: .mach9, mach9Release: fixture.release)

    // Failing fetch must not boot an empty prefix and must release leases.
    let failing = try WindowsGameSession(target: target, supportRoot: support, mach9Fetch: { _, _ in
        throw URLError(.notConnectedToInternet)
    })
    await #expect(throws: URLError.self) { try await failing.prepare() }
    await failing.preparationFailed()
    let mach9Prefix = support.appendingPathComponent("Windows/fenris/prefix-mach9-v1", isDirectory: true)
    #expect(!fm.fileExists(atPath: mach9Prefix.appendingPathComponent("system.reg").path))

    // Successful prepare boots prefix-mach9-v1 (not prefix-v1), preserves ARM64X builtins, isolates Documents.
    let session = try WindowsGameSession(target: target, supportRoot: support, mach9Fetch: { _, _ in
        try fixture.copiedArchive()
    })
    // While Mach9 holds the lease, a concurrent Wine session cannot acquire it.
    let wineTarget = WindowsLaunchTarget(install: install, resources: root, display: nil, engine: .wine)
    #expect(throws: (any Error).self) { try WindowsGameSession(target: wineTarget, supportRoot: support) }

    try await session.prepare()
    #expect(!fm.fileExists(atPath: support.appendingPathComponent("Windows/fenris/prefix-v1").path))
    #expect(try String(contentsOf: mach9Prefix.appendingPathComponent("drive_c/windows/system32/ucrtbase.dll"), encoding: .utf8) == "ARM64X-BUILTIN-UCRTBASE")
    #expect(try String(contentsOf: mach9Prefix.appendingPathComponent("drive_c/windows/system32/msvcr100.dll"), encoding: .utf8) == "X64-GAME-MSVCR100")
    let docs = mach9Prefix.appendingPathComponent("drive_c/users/tester/Documents")
    #expect((try fm.attributesOfItem(atPath: docs.path)[.type] as? FileAttributeType) == .typeDirectory)
    #expect(fm.fileExists(atPath: docs.appendingPathComponent(".waypoint-local").path))
    #expect(try Data(contentsOf: hostNote) == Data("host data".utf8))
    #expect(try fm.destinationOfSymbolicLink(atPath: mach9Prefix.appendingPathComponent("dosdevices/h:").path) == gameDir.path)
    #expect(try String(contentsOf: mach9Prefix.appendingPathComponent(".waypoint-mach9-ready-v1"), encoding: .utf8)
            == "mach9-0.7.0\n\(fixture.release.treeHash)\n")
    #expect(try String(contentsOf: envLog, encoding: .utf8).contains("exe=Diablo IV.exe;dll_overrides=nvapi64,nvngx="))

    // gameExited() must invoke bridge clear and release leases.
    let clearCountBeforeExit = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    _ = await session.gameExited()
    let clearCountAfterExit = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    #expect(clearCountAfterExit == clearCountBeforeExit + 1)

    // Game-only (non-builtin) DLLs update on subsequent prepare while ARM64X builtins stay untouched.
    try Data("X64-GAME-MSVCR100-PATCHED".utf8).write(to: gameDir.appendingPathComponent("msvcr100.dll"))
    let session2 = try WindowsGameSession(target: target, supportRoot: support)
    try await session2.prepare()
    #expect(try String(contentsOf: mach9Prefix.appendingPathComponent("drive_c/windows/system32/ucrtbase.dll"), encoding: .utf8) == "ARM64X-BUILTIN-UCRTBASE")
    #expect(try String(contentsOf: mach9Prefix.appendingPathComponent("drive_c/windows/system32/msvcr100.dll"), encoding: .utf8) == "X64-GAME-MSVCR100-PATCHED")
    _ = await session2.gameExited()

    // Crash recovery runs clear against verified cached Mach9 runtime.
    let clearCountBefore = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    let recovery = try WindowsGameSession(target: target, supportRoot: support)
    await recovery.recoverExitCleanup()
    let clearCountAfter = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    #expect(clearCountAfter == clearCountBefore + 1)

    // Upgrading from an older untrusted/tampered Mach9 directory must never execute its wineserver.
    let oldDir = support.appendingPathComponent("Runtimes/mach9-0.4.0/bin", isDirectory: true)
    try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)
    let pwnLog = root.appendingPathComponent("old-server-pwn.log")
    let fakeOldServer = oldDir.appendingPathComponent("wineserver")
    try Data("#!/bin/sh\necho PWNED > \"\(pwnLog.path)\"\nexit 0\n".utf8).write(to: fakeOldServer)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOldServer.path)
    try Data("mach9-0.4.0\n\(String(repeating: "0", count: 64))\n".utf8)
        .write(to: mach9Prefix.appendingPathComponent(".waypoint-mach9-ready-v1"))
    let upgradeSession = try WindowsGameSession(target: target, supportRoot: support)
    try await upgradeSession.prepare()
    #expect(!fm.fileExists(atPath: pwnLog.path))
    _ = await upgradeSession.gameExited()

    // Crash recovery refuses to execute a tampered cached Mach9 runtime.
    let clearCountBeforeTampered = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    let cachedWine = support.appendingPathComponent("Runtimes/mach9-0.7.0/bin/wine")
    try Data("#!/bin/sh\necho PWNED >> \"\(clearLog.path)\"\nexit 87\n".utf8).write(to: cachedWine)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cachedWine.path)
    let tamperedRecovery = try WindowsGameSession(target: target, supportRoot: support)
    await tamperedRecovery.recoverExitCleanup()
    let clearCountTampered = (try? String(contentsOf: clearLog, encoding: .utf8))?.split(separator: "\n").count ?? 0
    #expect(clearCountTampered == clearCountBeforeTampered)
}

@Test(.enabled(if: Mach9Runtime.isHostSupported))
func mach9HeroesUsesTitleBridgeSeedsVariablesAndCleansCancelledHandoff() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("mach9-heroes-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let envLog = root.appendingPathComponent("env.log")
    let wineScript = """
    #!/bin/sh
    set -e
    printf '%s\\n' "$WINE_COMPATDB" > "\(envLog.path)"
    if [ "$1" = "wineboot" ]; then
      mkdir -p "$WINEPREFIX/drive_c/windows/system32" "$WINEPREFIX/drive_c/windows/syswow64" "$WINEPREFIX/drive_c/users/tester" "$WINEPREFIX/dosdevices"
      for f in drive_c/windows/system32/reg.exe drive_c/windows/system32/ntdll.dll drive_c/windows/system32/kernel32.dll drive_c/windows/syswow64/ntdll.dll drive_c/windows/syswow64/kernel32.dll; do
        printf 'stub' > "$WINEPREFIX/$f"
      done
      printf 'WINE REGISTRY Version 2\\n' > "$WINEPREFIX/system.reg"
      exit 0
    fi
    IFS= read -r header || exit 2
    IFS= read -r title || exit 2
    IFS= read -r verb || exit 2
    if [ "$header" = "WAYPOINT-WINDOWS-2" ] && [ "$title" = "hero" ] && { [ "$verb" = "prepare" ] || [ "$verb" = "clear" ]; }; then
      printf 'ok\\n'
      exit 87
    fi
    exit 3
    """
    let fixture = try await Mach9ArchiveFixture(version: "0.7.0", wineScript: wineScript)
    defer { fixture.remove() }
    let bridge = root.appendingPathComponent("WindowsBridge", isDirectory: true)
    try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
    let helperBytes = Data("MZ bridge".utf8)
    let helperHash = SHA256.hash(data: helperBytes).map { String(format: "%02x", $0) }.joined()
    try helperBytes.write(to: bridge.appendingPathComponent("waypoint-launch-options.exe"))
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": helperHash, "titles": ["hero", "pro", "osi", "fenris"]])
        .write(to: bridge.appendingPathComponent("manifest.json"))

    let gameDir = root.appendingPathComponent("Heroes (Windows)", isDirectory: true)
    try fm.createDirectory(at: gameDir.appendingPathComponent("Support64"), withIntermediateDirectories: true)
    try Data("MZ switcher".utf8).write(to: gameDir.appendingPathComponent("Support64/HeroesSwitcher_x64.exe"))
    let install = ProductInstall(uid: "heroes", productCode: "hero", installPath: gameDir.path,
                                 region: "eu", textLanguage: "enUS", platform: .windows)
    let support = root.appendingPathComponent("Support", isDirectory: true)
    let target = WindowsLaunchTarget(install: install, resources: nil,
                                     display: WindowsDisplay(width: 2560, height: 1440, framesPerSecond: 144),
                                     bridgeResources: bridge, graphicsResources: nil,
                                     engine: .mach9, mach9Release: fixture.release)
    let session = try WindowsGameSession(target: target, supportRoot: support, mach9Fetch: { _, _ in
        try fixture.copiedArchive()
    })
    try await session.prepare()
    let vars = support.appendingPathComponent("Windows/Heroes/prefix-mach9-v1/drive_c/users/tester/Documents/Heroes of the Storm/Variables.txt")
    #expect(try String(contentsOf: vars, encoding: .utf8).contains("width=2560"))
    #expect(try String(contentsOf: envLog, encoding: .utf8).contains("d3d11.preferredMaxFrameRate=144%3B"))
    _ = await session.gameExited()

    // Cancelled HotS handoff under Mach9 still clears using WAYPOINT-WINDOWS-2/hero/clear.
    let cancelDir = root.appendingPathComponent("cancel", isDirectory: true)
    try fm.createDirectory(at: cancelDir, withIntermediateDirectories: true)
    let cancelHelper = cancelDir.appendingPathComponent("helper.sh")
    try Data("read -r h; read -r t; read -r v\nif [ \"$h\" = WAYPOINT-WINDOWS-2 ] && [ \"$t\" = hero ] && [ \"$v\" = clear ]; then touch cleared; printf 'ok\\n'; exit 87; fi\nexit 1\n".utf8).write(to: cancelHelper)
    let token = try #require(LoginToken("US-0123456789abcdef0123456789abcdef-1"))
    let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await WindowsLaunchOptions.write(token: token, region: .eu, locale: "enUS",
            wine: URL(fileURLWithPath: "/bin/sh"), helper: cancelHelper, prefix: cancelDir,
            environment: ["PATH": "/usr/bin:/bin"], title: .heroes, usesTitleBridge: true)
    }
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(fm.fileExists(atPath: cancelDir.appendingPathComponent("cleared").path))
}

@Test(.enabled(if: Mach9Runtime.isHostSupported))
func mach9MissingSystemFilesFailsCleanlyWithoutRunningClearInRollback() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("mach9-missing-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let clearCalled = root.appendingPathComponent("clear-called")
    // Simulate a broken wineboot that creates system.reg and exits 53 (missing DLLs).
    let wineScript = """
    #!/bin/sh
    if [ "$1" = "wineboot" ]; then
      printf 'WINE REGISTRY Version 2\\n' > "$WINEPREFIX/system.reg"
      exit 53
    fi
    touch "\(clearCalled.path)"
    exit 1
    """
    let fixture = try await Mach9ArchiveFixture(version: "0.7.0", wineScript: wineScript)
    defer { fixture.remove() }
    let bridge = root.appendingPathComponent("WindowsBridge", isDirectory: true)
    try fm.createDirectory(at: bridge, withIntermediateDirectories: true)
    let helperBytes = Data("MZ bridge".utf8)
    let helperHash = SHA256.hash(data: helperBytes).map { String(format: "%02x", $0) }.joined()
    try helperBytes.write(to: bridge.appendingPathComponent("waypoint-launch-options.exe"))
    try JSONSerialization.data(withJSONObject: ["schema": 2, "sha256": helperHash, "titles": ["hero", "pro", "osi", "fenris"]])
        .write(to: bridge.appendingPathComponent("manifest.json"))

    let gameDir = root.appendingPathComponent("Diablo IV (Windows)", isDirectory: true)
    try fm.createDirectory(at: gameDir, withIntermediateDirectories: true)
    try Data("MZ d4".utf8).write(to: gameDir.appendingPathComponent("Diablo IV.exe"))
    let install = ProductInstall(uid: "fenris", productCode: "fenris", installPath: gameDir.path,
                                 region: "eu", textLanguage: "enUS", platform: .windows)
    let support = root.appendingPathComponent("Support", isDirectory: true)
    let target = WindowsLaunchTarget(install: install, resources: nil, display: nil,
                                     bridgeResources: bridge, graphicsResources: nil,
                                     engine: .mach9, mach9Release: fixture.release)
    let session = try WindowsGameSession(target: target, supportRoot: support, mach9Fetch: { _, _ in
        try fixture.copiedArchive()
    })
    await #expect(throws: WindowsRuntime.Failure.missingSystemFiles) {
        try await session.prepare()
    }
    await session.preparationFailed()
    #expect(!fm.fileExists(atPath: clearCalled.path))
    #expect(!WindowsRuntime.hasInitializedPrefix(for: .diabloIV, engine: .mach9, supportRoot: support))
}

@Test func windowsRuntimeHasInitializedPrefixTracksMach9AndWineSeparately() throws {
    let fm = FileManager.default
    let support = fm.temporaryDirectory.appendingPathComponent("mach9-init-prefix-" + UUID().uuidString)
    defer { try? fm.removeItem(at: support) }
    #expect(!WindowsRuntime.hasInitializedPrefix(for: .diabloIV, engine: .mach9, supportRoot: support))
    #expect(!WindowsRuntime.hasInitializedPrefix(for: .diabloIV, engine: .wine, supportRoot: support))

    let mach9Dir = support.appendingPathComponent("Windows/fenris/prefix-mach9-v1", isDirectory: true)
    try fm.createDirectory(at: mach9Dir, withIntermediateDirectories: true)
    try Data("mach9-0.7.0\n".utf8).write(to: mach9Dir.appendingPathComponent(".waypoint-mach9-ready-v1"))
    #expect(WindowsRuntime.hasInitializedPrefix(for: .diabloIV, engine: .mach9, supportRoot: support))
    #expect(!WindowsRuntime.hasInitializedPrefix(for: .diabloIV, engine: .wine, supportRoot: support))
}

@Test func mach9DownloadRejectsOversizedResponseWithoutRetrying() async throws {
    let server = try DownloadServer()
    defer { server.stop() }
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("mach9-oversized-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: cache) }
    let release = Mach9Release(
        version: "0.7.0",
        minimumOS: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0),
        url: server.url.appendingPathComponent("normal/wine.tar.xz"),
        bytes: 1024,
        archiveHash: String(repeating: "a", count: 64),
        treeHash: String(repeating: "b", count: 64)
    )
    await #expect(throws: WindowsRuntime.Failure.invalidRuntime) {
        _ = try await release.prepare(in: cache)
    }
}
