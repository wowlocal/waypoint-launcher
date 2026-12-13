import Foundation
import Testing
@testable import WaypointCore

@Test func editionsUseTheirMeasuredProfilesAndWrathKeepsItsPrefix() {
    // Wrath's original prefix and launch stay as they were.
    #expect(LegacyRuntime.prefixName(for: .wrath) == "prefix-v1")
    let prefixes = LegacyClient.Edition.allCases.map(LegacyRuntime.prefixName)
    #expect(Set(prefixes).count == prefixes.count)
    for edition in LegacyClient.Edition.allCases {
        switch edition {
        case .vanilla, .burningCrusade, .wrath:
            #expect(edition.graphics == .direct3D9 && LegacyRuntime.arguments(for: edition, configuredAPI: nil).isEmpty)
        case .cataclysm, .mists:
            // 4.3.4 falls back to Direct3D 9 without it; 5.4.8 already defaults to 11.
            #expect(edition.graphics == .direct3D11 && LegacyRuntime.arguments(for: edition, configuredAPI: nil) == ["-d3d11"])
            // A graphics API the player set in Config.wtf wins.
            #expect(LegacyRuntime.arguments(for: edition, configuredAPI: "D3D9").isEmpty)
        }
    }
    #expect(LegacyRuntime.Failure.unsupported(.mists).errorDescription?.hasPrefix("Mists of Pandaria requires") == true)
    // A refused start names the release that holds it up.
    #expect(LegacyRuntime.Failure.busy(.burningCrusade).errorDescription?.hasPrefix("The Burning Crusade is already running") == true)
}

@Test func playersGraphicsChoiceIsReadFromConfig() throws {
    let fm = FileManager.default
    let game = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: game) }
    #expect(LegacyServerSettings.configuredGraphicsAPI(in: game) == nil)
    try fm.createDirectory(at: game.appendingPathComponent("WTF"), withIntermediateDirectories: true)
    try Data("SET realmlist \"a\"\r\nSET gxApi \"D3D9\"\r\n".utf8).write(to: game.appendingPathComponent("WTF/Config.wtf"))
    #expect(LegacyServerSettings.configuredGraphicsAPI(in: game) == "D3D9")
}

@Test func wrathEnvironmentUsesItsOwnPrefixAndTheQualifiedD3D9Profile() {
    let prefix = URL(fileURLWithPath: "/private/test/wrath")
    let inherited = ["HOME": "/Users/player", "TMPDIR": "/tmp", "LANG": "en_US.UTF-8",
                     "WINEPREFIX": "/unrelated", "WINE_COMPATDB_FILE": "/other-rules",
                     "DXVK_CONFIG": "other", "MTLD3D_CONFIG": "render.scale=.5",
                     "DYLD_INSERT_LIBRARIES": "/something", "TOKEN": "test"]
    let env = LegacyRuntime.environment(prefix: prefix, inherited: inherited)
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
    try LegacyRuntime.privateDirectory(cache)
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
    await #expect(throws: LegacyRuntime.Failure.invalidEngine) {
        try await release.prepare(in: cache, fetch: { _, _ in
            var corrupted = try Data(contentsOf: archive)
            corrupted[0] ^= 0x80
            let file = scratch.appendingPathComponent(UUID().uuidString)
            try corrupted.write(to: file)
            return file
        }, progress: { _ in })
    }
    #expect(try fm.contentsOfDirectory(atPath: cache.path).filter { $0 != ".lock" }.isEmpty, "No unverified engine is left behind")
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
    #expect(throws: LegacyRuntime.Failure.invalidEngine) { try LegacyRuntime.privateDirectory(link) }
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
    #expect(LegacyRuntime.running(in: game, processes: external) == [child.processIdentifier])
    #expect(LegacyRuntime.running(in: game.appendingPathComponent("Other"), processes: external).isEmpty)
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
    #expect(try !LegacyRuntime.resetIncompleteSetup(in: prefix))
    #expect(!fm.fileExists(atPath: marker.path))
    #expect(try String(contentsOf: user, encoding: .utf8) == "user data")
    for name in ["reg.exe", "kernel32.dll", "ntdll.dll"] {
        try Data([1]).write(to: system.appendingPathComponent(name))
    }
    #expect(try !LegacyRuntime.resetIncompleteSetup(in: prefix))
    let guest = prefix.appendingPathComponent("drive_c/windows/syswow64")
    try fm.createDirectory(at: guest, withIntermediateDirectories: false)
    try Data([1]).write(to: guest.appendingPathComponent("kernel32.dll"))
    let ntdll = guest.appendingPathComponent("ntdll.dll")
    try Data().write(to: ntdll)
    #expect(try !LegacyRuntime.resetIncompleteSetup(in: prefix))
    try Data([1]).write(to: ntdll)
    try Data().write(to: marker)
    #expect(try LegacyRuntime.resetIncompleteSetup(in: prefix))
    #expect(fm.fileExists(atPath: marker.path))
}

/// Concurrent first starts share one engine download; an unrelated download
/// (here, another engine version) proceeds meanwhile instead of queueing.
@Test func concurrentEngineRequestsShareOneDownloadWhileOthersProceed() async throws {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent("waypoint-test-shared-" + UUID().uuidString)
    defer { try? fm.removeItem(at: scratch) }
    func makeRelease(_ name: String) async throws -> (Mach9Release, URL) {
        let source = scratch.appendingPathComponent("src-" + name)
        let bin = source.appendingPathComponent("wine/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("loader \(name)".utf8).write(to: bin.appendingPathComponent("wine"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("wine").path)
        let archive = scratch.appendingPathComponent(name + ".tar.xz")
        try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                                   arguments: ["-cJf", archive.path, "-C", source.path, "wine"],
                                   directory: source, environment: ["PATH": "/usr/bin:/bin"])
        let release = Mach9Release(version: name, url: URL(string: "https://example.invalid/\(name).tar.xz")!,
                                   bytes: Int64(try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize!),
                                   archiveHash: try WindowsRuntime.sha256(archive),
                                   treeHash: try Mach9Release.digest(source.appendingPathComponent("wine")))
        return (release, archive)
    }
    let (slow, slowArchive) = try await makeRelease("slow")
    let (other, otherArchive) = try await makeRelease("other")
    let cache = scratch.appendingPathComponent("cache")
    try LegacyRuntime.privateDirectory(cache)

    final class Counter: @unchecked Sendable {
        let lock = NSLock(); var fetches = 0; var progress: [Int: Int] = [:]
        var released = false
        func bump() { lock.withLock { fetches += 1 } }
        func saw(_ caller: Int) { lock.withLock { progress[caller, default: 0] += 1 } }
    }
    let counter = Counter()
    let gate = AsyncStream<Void>.makeStream()
    let copy: @Sendable (URL) -> URL = { archive in
        let file = scratch.appendingPathComponent(UUID().uuidString)
        try! FileManager.default.copyItem(at: archive, to: file)
        return file
    }
    let slowFetch: Mach9Release.Fetch = { release, progress in
        counter.bump()
        progress(UpdateProgress(completedBytes: 1, totalBytes: UInt64(release.bytes), completedFiles: 0, totalFiles: 1))
        for await _ in gate.stream { break }   // Held until the other download has finished.
        return copy(slowArchive)
    }
    async let first = slow.prepare(in: cache, fetch: slowFetch) { _ in counter.saw(1) }
    // Wait until the first request's download has started.
    while counter.lock.withLock({ counter.fetches }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
    async let second = slow.prepare(in: cache, fetch: slowFetch) { _ in counter.saw(2) }
    try await Task.sleep(for: .milliseconds(100))
    // A different engine in another cache is not held behind the slow download.
    let otherCache = scratch.appendingPathComponent("other-cache")
    try LegacyRuntime.privateDirectory(otherCache)
    let unrelated = try await other.prepare(in: otherCache, fetch: { _, _ in copy(otherArchive) }, progress: { _ in })
    let unrelatedDigest = try Mach9Release.digest(unrelated)
    #expect(unrelatedDigest == other.treeHash)
    gate.continuation.yield(); gate.continuation.finish()
    let (a, b) = try await (first, second)
    let digest = try Mach9Release.digest(a)
    #expect(a == b && digest == slow.treeHash)
    #expect(counter.fetches == 1, "The second request must join the first download")
    #expect((counter.progress[1] ?? 0) > 0 && (counter.progress[2] ?? 0) > 0, "Both rows see progress")
    #expect(SharedPreparation.engines.count == 0)
    // Later starts reuse the verified cache without downloading.
    let cached = try await slow.prepare(in: cache, fetch: { _, _ in
        Issue.record("A verified engine was downloaded again")
        throw URLError(.notConnectedToInternet)
    }, progress: { _ in })
    #expect(cached == a)
}

/// Different releases hold different launch leases; Wrath's prefix name is unchanged.
@Test func editionsDoNotShareALaunchLease() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: home) }
    let leases = try LegacyClient.Edition.allCases.map {
        try PrefixLease(file: home.appendingPathComponent("launch-\(LegacyRuntime.prefixName(for: $0)).lock"))
    }
    #expect(throws: (any Error).self) {
        try PrefixLease(file: home.appendingPathComponent("launch-\(LegacyRuntime.prefixName(for: .mists)).lock"))
    }
    leases.forEach { $0.release() }
}

/// The engine's own transfer (network retry, shared bandwidth limiter) doesn't
/// hold up another download: one completes while the engine's is stalled midway.
@Test func anotherDownloadFinishesWhileTheEngineDownloadIsInFlight() async throws {
    let fm = FileManager.default
    let scratch = fm.temporaryDirectory.appendingPathComponent("waypoint-test-parallel-" + UUID().uuidString)
    defer { try? fm.removeItem(at: scratch) }
    let source = scratch.appendingPathComponent("src/wine/bin")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    // Incompressible, so the archive is large enough to stall partway.
    var random = Data(count: 1 << 20)
    random.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, 1 << 20, $0.baseAddress!) }
    try random.write(to: source.appendingPathComponent("wine"))
    let served = scratch.appendingPathComponent("served")
    try fm.createDirectory(at: served, withIntermediateDirectories: true)
    let archive = served.appendingPathComponent("engine.tar.xz")
    try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/tar"),
                               arguments: ["-cJf", archive.path, "-C", scratch.appendingPathComponent("src").path, "wine"],
                               directory: scratch, environment: ["PATH": "/usr/bin:/bin"])
    try Data(repeating: 7, count: 256 * 1024).write(to: served.appendingPathComponent("other.bin"))

    // Sends the engine's first 64 KB, then holds the rest until "release" exists.
    let script = #"""
    import http.server, os, socketserver, sys, time
    root = sys.argv[1]
    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def do_GET(self):
            data = open(os.path.join(root, self.path.lstrip("/")), "rb").read()
            self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers()
            if self.path == "/engine.tar.xz":
                self.wfile.write(data[:65536]); self.wfile.flush()
                while not os.path.exists(os.path.join(root, "release")): time.sleep(0.02)
                self.wfile.write(data[65536:])
            else:
                self.wfile.write(data)
    class S(socketserver.ThreadingMixIn, http.server.HTTPServer): daemon_threads = True
    s = S(("127.0.0.1", 0), H); print(s.server_address[1], flush=True); s.serve_forever()
    """#
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    server.arguments = ["-u", "-c", script, served.path]
    let output = Pipe()
    server.standardOutput = output
    try server.run()
    defer { server.terminate() }
    var line = Data()
    while let byte = try output.fileHandleForReading.read(upToCount: 1), !byte.isEmpty, byte != Data([10]) { line += byte }
    let base = try #require(URL(string: "http://127.0.0.1:\(String(decoding: line, as: UTF8.self))"))

    let release = Mach9Release(version: "parallel", url: base.appendingPathComponent("engine.tar.xz"),
                               bytes: Int64(try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize!),
                               archiveHash: try WindowsRuntime.sha256(archive),
                               treeHash: try Mach9Release.digest(scratch.appendingPathComponent("src/wine")))
    let cache = scratch.appendingPathComponent("cache")
    try LegacyRuntime.privateDirectory(cache)
    final class Seen: @unchecked Sendable {
        let lock = NSLock(); var bytes: UInt64 = 0; var done = false
    }
    let seen = Seen()
    let engine = Task {
        defer { seen.lock.withLock { seen.done = true } }
        return try await release.prepare(in: cache) { update in
            seen.lock.withLock { seen.bytes = max(seen.bytes, update.completedBytes) }
        }
    }
    let deadline = ContinuousClock.now + .seconds(20)
    while seen.lock.withLock({ seen.bytes }) == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(seen.lock.withLock { seen.bytes } > 0, "The engine download started")

    let transfer = DownloadTransfer(limiter: .shared, maximumBytes: 1 << 20) { _, _ in }
    let (file, response) = try await transfer.download(session: .shared,
                                                       request: URLRequest(url: base.appendingPathComponent("other.bin")))
    defer { try? fm.removeItem(at: file) }
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(try Data(contentsOf: file).count == 256 * 1024)
    #expect(seen.lock.withLock { !seen.done }, "The other download finished while the engine was still downloading")

    try Data().write(to: served.appendingPathComponent("release"))
    let installed = try await engine.value
    let digest = try Mach9Release.digest(installed)
    #expect(digest == release.treeHash)
}
