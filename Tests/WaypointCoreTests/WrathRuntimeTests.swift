import Foundation
import Testing
@testable import WaypointCore

@Test func wrathEnvironmentUsesItsOwnPrefixAndTheQualifiedD3D9Profile() {
    let prefix = URL(fileURLWithPath: "/private/test/wrath")
    let inherited = ["HOME": "/Users/player", "TMPDIR": "/tmp", "LANG": "en_US.UTF-8",
                     "WINEPREFIX": "/unrelated", "WINE_COMPATDB_FILE": "/other-rules",
                     "DXVK_CONFIG": "other", "MTLD3D_CONFIG": "render.scale=.5",
                     "DYLD_INSERT_LIBRARIES": "/something", "TOKEN": "test"]
    let env = WrathRuntime.environment(prefix: prefix, inherited: inherited)
    #expect(env["WINEPREFIX"] == prefix.path)
    #expect(env["WINE_COMPATDB"] == "exe=Wow.exe;d3d9=mtld3d")
    #expect(env["MTLD3D_CONFIG"] == "render.scale=1.0;present.maxFps=0;color.hdr.enable=false")
    #expect(env["LANG"] == inherited["LANG"])
    for key in ["WINE_COMPATDB_FILE", "DXVK_CONFIG", "DYLD_INSERT_LIBRARIES", "TOKEN"] {
        #expect(env[key] == nil)
    }
}

@Test func wrathRuntimeVerifiesBeforeExtractionReusesOfflineAndRepairsDamage() async throws {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent("waypoint-test-wrath-" + UUID().uuidString)
    defer { try? fm.removeItem(at: scratch) }
    let root = scratch.appendingPathComponent("wine")
    let bin = root.appendingPathComponent("bin")
    let wine = bin.appendingPathComponent("wine")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    try Data("fake loader".utf8).write(to: wine)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wine.path)
    try fm.createSymbolicLink(atPath: bin.appendingPathComponent("wine-link").path, withDestinationPath: "wine")
    let cache = scratch.appendingPathComponent("cache")
    try WrathRuntime.privateDirectory(cache)
    let archive = scratch.appendingPathComponent("engine.tar.xz")
    try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                               arguments: ["-cJf", archive.path, "-C", scratch.path, "wine"],
                               directory: scratch, environment: ["PATH": "/usr/bin:/bin"])
    let release = Mach9Release(version: "fixture", url: URL(string: "https://example.invalid/fixture.tar.xz")!,
                               bytes: Int64(try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize!),
                               archiveHash: try WindowsRuntime.sha256(archive), treeHash: try Mach9Release.digest(root))
    let copy: Mach9Release.Fetch = { _, _ in
        let file = scratch.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: archive, to: file)
        return file
    }
    await #expect(throws: WrathRuntime.Failure.invalidEngine) {
        try await release.prepare(in: cache, fetch: { _, _ in
            var corrupted = try Data(contentsOf: archive)
            corrupted[0] ^= 0x80
            let file = scratch.appendingPathComponent(UUID().uuidString)
            try corrupted.write(to: file)
            return file
        }, progress: { _ in })
    }
    #expect(try fm.contentsOfDirectory(atPath: cache.path).isEmpty)
    let installed = try await release.prepare(in: cache, fetch: copy, progress: { _ in })
    let fromCache = try await release.prepare(in: cache, fetch: { _, _ in
        Issue.record("Verified Mach9 cache triggered another download")
        throw URLError(.notConnectedToInternet)
    }, progress: { _ in })
    #expect(installed == fromCache)
    let link = installed.appendingPathComponent("bin/wine-link")
    try fm.removeItem(at: link)
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/false")
    let repaired = try await release.prepare(in: cache, fetch: copy, progress: { _ in })
    #expect(repaired == installed)
    #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "wine")
    #expect(try Mach9Release.digest(repaired) == release.treeHash)
}

@Test func wrathRuntimeRejectsSymlinkedPrivateDirectories() throws {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: scratch) }
    let link = scratch.appendingPathComponent("prefix-v1")
    try fm.createSymbolicLink(at: link, withDestinationURL: scratch)
    #expect(throws: WrathRuntime.Failure.invalidEngine) { try WrathRuntime.privateDirectory(link) }
}

@Test func wrathRuntimeRecognizesSameClientUnderAnotherWine() throws {
    let fm = FileManager.default
    let game = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: game, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: game) }
    // A FIFO keeps the stand-in loader alive with Wow.exe as its first argument.
    let fifo = game.appendingPathComponent("Wow.exe")
    try #require(mkfifo(fifo.path, 0o600) == 0)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/cat")
    child.arguments = [fifo.path]
    child.currentDirectoryURL = game
    try child.run()
    defer { child.terminate(); child.waitUntilExit() }
    let external = [(pid: child.processIdentifier, path: "/opt/another-wine/bin/wine")]
    #expect(WrathRuntime.running(in: game, processes: external) == [child.processIdentifier])
    #expect(WrathRuntime.running(in: game.appendingPathComponent("Other"), processes: external).isEmpty)
}

@Test func wrathRuntimeRearmsInterruptedPrefixSetupWithoutTouchingUserData() throws {
    let fm = FileManager.default
    let prefix = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let system = prefix.appendingPathComponent("drive_c/windows/system32")
    try fm.createDirectory(at: system, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: prefix) }
    let marker = prefix.appendingPathComponent(".update-timestamp")
    let user = prefix.appendingPathComponent("user.reg")
    try Data("user data".utf8).write(to: user)
    try Data().write(to: marker)
    #expect(try !WrathRuntime.resetIncompleteSetup(in: prefix))
    #expect(!fm.fileExists(atPath: marker.path))
    #expect(try String(contentsOf: user, encoding: .utf8) == "user data")
    for name in ["reg.exe", "kernel32.dll", "ntdll.dll"] {
        try Data([1]).write(to: system.appendingPathComponent(name))
    }
    #expect(try !WrathRuntime.resetIncompleteSetup(in: prefix))
    let guest = prefix.appendingPathComponent("drive_c/windows/syswow64")
    try fm.createDirectory(at: guest, withIntermediateDirectories: false)
    try Data([1]).write(to: guest.appendingPathComponent("kernel32.dll"))
    let ntdll = guest.appendingPathComponent("ntdll.dll")
    try Data().write(to: ntdll)
    #expect(try !WrathRuntime.resetIncompleteSetup(in: prefix))
    try Data([1]).write(to: ntdll)
    try Data().write(to: marker)
    #expect(try WrathRuntime.resetIncompleteSetup(in: prefix))
    #expect(fm.fileExists(atPath: marker.path))
}
