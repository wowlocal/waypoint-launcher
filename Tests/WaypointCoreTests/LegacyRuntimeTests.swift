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

// MARK: - Shared download, cancellation and launch, end to end

private final class FetchCount: @unchecked Sendable {
    let lock = NSLock()
    var fetches = 0
    var finished = false
    func bump() { lock.withLock { fetches += 1 } }
    var count: Int { lock.withLock { fetches } }
}

/// A scratch folder by its real path, as running processes report their folders.
private func realScratch(_ name: String) throws -> URL {
    let base = FileManager.default.temporaryDirectory
    guard let resolved = realpath(base.path, nil) else { throw POSIXError(.ENOENT) }
    defer { free(resolved) }
    let url = URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        .appendingPathComponent("waypoint-\(name)-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// An engine archive holding `files` (relative path → executable source file).
private func makeEngine(_ name: String, in scratch: URL, files: [String: URL] = [:]) async throws -> (Mach9Release, URL) {
    let fm = FileManager.default
    let source = scratch.appendingPathComponent("src-" + name)
    let bin = source.appendingPathComponent("wine/bin")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    if files.isEmpty {
        try Data("loader \(name)".utf8).write(to: bin.appendingPathComponent("wine"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("wine").path)
    }
    for (path, file) in files { try fm.copyItem(at: file, to: source.appendingPathComponent("wine/" + path)) }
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

private func copying(_ archive: URL, into scratch: URL) -> @Sendable () throws -> URL {
    {
        let file = scratch.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: archive, to: file)
        return file
    }
}

/// A failed shared download reaches every waiter once, and the next Play retries.
@Test func aFailedSharedDownloadReachesEveryWaiterAndTheNextPlayRetries() async throws {
    let fm = FileManager.default
    let scratch = try realScratch("shared-failure")
    defer { try? fm.removeItem(at: scratch) }
    let (release, archive) = try await makeEngine("failing", in: scratch)
    let cache = scratch.appendingPathComponent("cache")
    try LegacyRuntime.privateDirectory(cache)
    let count = FetchCount()
    let gate = AsyncStream<Void>.makeStream()
    let failing: Mach9Release.Fetch = { _, _ in
        count.bump()
        for await _ in gate.stream { break }
        throw URLError(.cannotConnectToHost)
    }
    async let first: URL = release.prepare(in: cache, fetch: failing) { _ in }
    while count.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
    async let second: URL = release.prepare(in: cache, fetch: failing) { _ in }
    try await Task.sleep(for: .milliseconds(100))
    gate.continuation.yield(); gate.continuation.finish()
    var failures = 0
    do { _ = try await first } catch { failures += 1 }
    do { _ = try await second } catch { failures += 1 }
    #expect(failures == 2 && count.count == 1)
    let make = copying(archive, into: scratch)
    let engine = try await release.prepare(in: cache, fetch: { _, _ in try make() }) { _ in }
    let digest = try Mach9Release.digest(engine)
    #expect(digest == release.treeHash)
}

/// A cancelled Play stops waiting at once; the download still fills the cache.
@Test func aCancelledPlayStopsWaitingWhileTheDownloadFinishesForLater() async throws {
    let fm = FileManager.default
    let scratch = try realScratch("cancel")
    defer { try? fm.removeItem(at: scratch) }
    let (release, archive) = try await makeEngine("cancel", in: scratch)
    let cache = scratch.appendingPathComponent("cache")
    try LegacyRuntime.privateDirectory(cache)
    let count = FetchCount()
    let gate = AsyncStream<Void>.makeStream()
    let make = copying(archive, into: scratch)
    let slow: Mach9Release.Fetch = { _, _ in
        count.bump()
        for await _ in gate.stream { break }
        return try make()
    }
    let waiter = Task { try await release.prepare(in: cache, fetch: slow) { _ in } }
    while count.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
    waiter.cancel()
    let result = await waiter.result
    #expect(throws: CancellationError.self) { try result.get() }
    gate.continuation.yield(); gate.continuation.finish()
    // The next Play joins or reuses that download rather than starting another.
    let engine = try await release.prepare(in: cache, fetch: slow) { _ in }
    let digest = try Mach9Release.digest(engine)
    #expect(digest == release.treeHash && count.count == 1)
}

/// Another Waypoint process filling the cache: Play waits for it instead of failing.
@Test func anotherProcessFillingTheCacheIsWaitedFor() async throws {
    let fm = FileManager.default
    let scratch = try realScratch("cache-lock")
    defer { try? fm.removeItem(at: scratch) }
    let (release, archive) = try await makeEngine("locked", in: scratch)
    let cache = scratch.appendingPathComponent("cache")
    try LegacyRuntime.privateDirectory(cache)
    let other = try PrefixLease(file: cache.appendingPathComponent(".lock"))
    let make = copying(archive, into: scratch)
    let count = FetchCount()
    let play = Task {
        defer { count.lock.withLock { count.finished = true } }
        return try await release.prepare(in: cache, fetch: { _, _ in count.bump(); return try make() }) { _ in }
    }
    try await Task.sleep(for: .milliseconds(600))
    #expect(count.lock.withLock { !count.finished && count.fetches == 0 }, "Waits while the other process holds the cache")
    other.release()
    let engine = try await play.value
    let digest = try Mach9Release.digest(engine)
    #expect(digest == release.treeHash)
}

/// `launch` itself, with a stand-in engine: different releases start together
/// on one download, each in its own prefix after clearing a stale wineserver;
/// the same release is refused from its folder or another copy; the verified
/// engine is reused; and Cataclysm gets -d3d11 only without a gxApi choice.
@Test func launchRunsReleasesSideBySideAndRefusesTheSameRelease() async throws {
    let fm = FileManager.default
    let scratch = try realScratch("launch")
    defer { try? fm.removeItem(at: scratch) }
    // Creates the prefix files on `reg add`, logs `wineserver -k`, otherwise
    // records its arguments and waits as the game.
    let source = scratch.appendingPathComponent("wine.c")
    try Data(#"""
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>
    #include <sys/stat.h>
    static void touch(const char *prefix, const char *rel) {
        char path[4096]; snprintf(path, sizeof path, "%s/%s", prefix, rel);
        for (char *p = path + 1; *p; p++) if (*p == '/') { *p = 0; mkdir(path, 0755); *p = '/'; }
        FILE *f = fopen(path, "w"); if (f) { fputs("x", f); fclose(f); }
    }
    int main(int argc, char **argv) {
        const char *prefix = getenv("WINEPREFIX");
        if (argc > 1 && strcmp(argv[1], "reg") == 0) {
            const char *files[] = {"drive_c/windows/system32/reg.exe", "drive_c/windows/system32/kernel32.dll",
                "drive_c/windows/system32/ntdll.dll", "drive_c/windows/syswow64/kernel32.dll",
                "drive_c/windows/syswow64/ntdll.dll", "user.reg"};
            for (int i = 0; i < 6; i++) touch(prefix, files[i]);
            return 0;
        }
        char path[4096];
        if (argc > 1 && strcmp(argv[1], "-k") == 0) { touch(prefix, "wineserver-k"); return 1; }
        snprintf(path, sizeof path, "%s/arguments", prefix);
        FILE *f = fopen(path, "w"); for (int i = 2; f && i < argc; i++) fprintf(f, "%s\n", argv[i]); if (f) fclose(f);
        for (;;) pause();
    }
    """#.utf8).write(to: source)
    let wine = scratch.appendingPathComponent("wine")
    try await ChildCommand.run(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                               arguments: ["clang", "-O", "-o", wine.path, source.path],
                               directory: scratch, environment: ProcessInfo.processInfo.environment, timeout: 120)
    let (release, archive) = try await makeEngine("0.4.0", in: scratch, files: ["bin/wine": wine, "bin/wineserver": wine])
    let count = FetchCount()
    let make = copying(archive, into: scratch)
    let fetch: Mach9Release.Fetch = { _, _ in
        count.bump()
        try await Task.sleep(for: .milliseconds(300))
        return try make()
    }
    let home = scratch.appendingPathComponent("home")
    let wrath = scratch.appendingPathComponent("wrath"), cata = scratch.appendingPathComponent("cata")
    let wrathCopy = scratch.appendingPathComponent("wrath-copy")
    try makeLegacyFixture(at: wrath, edition: .wrath)
    try makeLegacyFixture(at: cata, edition: .cataclysm)
    try makeLegacyFixture(at: wrathCopy, edition: .wrath)
    var pids: [Int32] = []
    defer { for pid in pids { kill(pid, SIGKILL) } }

    async let a = LegacyRuntime.launch(.wrath, in: wrath, home: home, fetch: fetch, release: release)
    async let b = LegacyRuntime.launch(.cataclysm, in: cata, home: home, fetch: fetch, release: release)
    let (wrathPID, cataPID) = try await (a, b)
    pids += [wrathPID, cataPID]
    #expect(wrathPID != cataPID && count.count == 1)
    for prefix in ["prefix-v1", "prefix-cataclysm-v1"] {
        #expect(fm.fileExists(atPath: home.appendingPathComponent(prefix + "/wineserver-k").path))
    }
    let wrathArguments = try String(contentsOf: home.appendingPathComponent("prefix-v1/arguments"), encoding: .utf8)
    let cataArguments = try String(contentsOf: home.appendingPathComponent("prefix-cataclysm-v1/arguments"), encoding: .utf8)
    #expect(wrathArguments.isEmpty && cataArguments == "-d3d11\n")

    await #expect(throws: LegacyRuntime.Failure.busy(.wrath)) {
        _ = try await LegacyRuntime.launch(.wrath, in: wrath, home: home, fetch: fetch, release: release)
    }
    await #expect(throws: LegacyRuntime.Failure.busy(.wrath)) {
        _ = try await LegacyRuntime.launch(.wrath, in: wrathCopy, home: home, fetch: fetch, release: release)
    }
    // Two starts of one release at once: exactly one runs.
    let vanilla = scratch.appendingPathComponent("vanilla")
    try makeLegacyFixture(at: vanilla, edition: .vanilla)
    @Sendable func start() async -> Result<Int32, Error> {
        do { return .success(try await LegacyRuntime.launch(.vanilla, in: vanilla, home: home, fetch: fetch, release: release)) }
        catch { return .failure(error) }
    }
    async let v1 = start()
    async let v2 = start()
    let starts = await [v1, v2]
    for case .success(let pid) in starts { pids.append(pid) }
    #expect(starts.filter { if case .success = $0 { true } else { false } }.count == 1)
    #expect(starts.contains { if case .failure(LegacyRuntime.Failure.busy(.vanilla)) = $0 { true } else { false } })
    #expect(count.count == 1, "The verified engine is reused")

    // A player's own graphics choice reaches the game unchanged.
    kill(cataPID, SIGKILL)
    while kill(cataPID, 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    try fm.createDirectory(at: cata.appendingPathComponent("WTF"), withIntermediateDirectories: true)
    try Data("SET gxApi \"D3D9\"\r\n".utf8).write(to: cata.appendingPathComponent("WTF/Config.wtf"))
    pids.append(try await LegacyRuntime.launch(.cataclysm, in: cata, home: home, fetch: fetch, release: release))
    let chosen = try String(contentsOf: home.appendingPathComponent("prefix-cataclysm-v1/arguments"), encoding: .utf8)
    #expect(chosen.isEmpty)
}
