import CryptoKit
import Foundation
import Testing
@testable import WaypointCore

private func wowBlob(_ byte: UInt8) -> Data {
    Data("BLTE".utf8) + Data(count: 4) + Data("N".utf8) + Data(repeating: byte, count: 8192)
}

private func wowItem(_ blob: Data) -> StorageItem {
    StorageItem(key: Key16(Data(Insecure.MD5.hash(data: blob)))!, size: UInt64(blob.count), fullKey: false)
}

private func existingWoWStorage(_ root: URL) throws -> URL {
    let dir = WoWStorageUpdate.storage(in: root)
    let seed = wowBlob(1)
    let writer = try CASCStorageWriter(directory: dir)
    try writer.append(key: wowItem(seed).key, blob: seed, fullKey: false)
    try writer.finish()
    // The next blob must roll over into a new data.NNN, as on the reported Mac.
    let file = try FileHandle(forWritingTo: dir.appendingPathComponent("data.000"))
    try file.truncate(atOffset: CASC.archiveSize - 100)
    try file.close()
    return dir
}

private func makeWoWPlan(_ root: URL, client: CDNClient, items: [StorageItem]) throws -> (CASCInstaller, CASCInstallPlan) {
    let product = try #require(InstallableProduct.forProduct("wow"))
    let install = product.install(at: root, region: .eu, language: "enUS", tagString: "OSX enUS")
    let target = ProductVersion(region: "eu", buildConfig: String(repeating: "a", count: 32),
                                cdnConfig: String(repeating: "b", count: 32), buildID: 2, name: "2.0")
    let config = try ProductConfig(json: Data("{}".utf8))
    let state = InstallStateStore(file: root.appendingPathComponent("qa-state.json"))
    var installer = CASCInstaller(product: product, install: install, config: config, store: state)
    installer.concurrency = 1
    var plan = CASCInstallPlan(install: install, product: product, config: config, target: target, cdn: client,
                               buildConfig: Data(), cdnConfig: Data(), archives: [], storage: items,
                               loose: UpdatePlan(install: install, target: target, cdn: client, files: [], deletions: []))
    plan.wowBaseline = try WoWStorageUpdate.Baseline(root: root, storage: WoWStorageUpdate.storage(in: root))
    return (installer, plan)
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil))
func pausingWoWRetailKeepsTheSharedStoragePlayableAndResumeReusesBytes() async throws {
    let fm = FileManager.default
    let server = try DownloadServer()
    defer { server.stop() }
    let root = server.directory.appendingPathComponent("World of Warcraft")
    // The final data component itself can be a symlink on an external install.
    let physical = server.directory.appendingPathComponent("Physical/data")
    try fm.createDirectory(at: physical, withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Data"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: root.appendingPathComponent("Data/data"), withDestinationURL: physical)
    let live = try existingWoWStorage(root)
    let baseline = try WoWStorageUpdate.Baseline(root: root, storage: live)
    let fixtures = server.directory.appendingPathComponent("fixtures")
    try fm.createDirectory(at: fixtures, withIntermediateDirectories: true)
    let blobs = [wowBlob(2), wowBlob(3)]
    let items = blobs.map(wowItem)
    for (item, blob) in zip(items, blobs) { try blob.write(to: fixtures.appendingPathComponent(item.key.hex)) }
    let client = server.client(["fixtures"])
    defer { client.session.invalidateAndCancel() }
    let (installer, plan) = try makeWoWPlan(root, client: client, items: items)
    let task = Task { try await installer.apply(plan) { _ in } }
    defer { task.cancel() }
    let deadline = ContinuousClock.now + .seconds(15)
    while (try? server.requests().count) != 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(try server.requests().count == 2)
    try WoWStorageUpdate.launchLock(root: root).release()
    task.cancel()
    await #expect(throws: (any Error).self) { try await task.value }
    try baseline.validate(root: root, storage: live)
    #expect(!fm.fileExists(atPath: live.appendingPathComponent("data.001").path))
    #expect(!fm.fileExists(atPath: live.appendingPathComponent(CASCStorageWriter.journalName).path))
    try WoWStorageUpdate.launchLock(root: root).release()
    let spool = WoWDownloadSpool(storage: live, key: plan.install.key)
    let saved = CASCInstaller.storedBytes(items.sorted { $0.key < $1.key }, in: live, spool: spool.directory)
    #expect(saved == items[0].size)
    var resumed = plan
    resumed.storedBytes = saved
    try Data().write(to: server.directory.appendingPathComponent("release"))
    // Hold the real lock through the final spawn boundary. The last download
    // can finish, but no archive or index becomes visible under this lock.
    let launch = try WoWStorageUpdate.launchLock(root: root)
    do {
        try await installer.apply(resumed) { _ in }
        Issue.record("The commit raced a launch")
    } catch UpdateError.storageBusy { }
    launch.release()
    try baseline.validate(root: root, storage: live)
    let beforeCommit = try server.requests().count
    try await installer.apply(resumed) { _ in }
    #expect(try server.requests().count == beforeCommit)
    #expect(try server.requests().filter { $0["file"] == items[0].key.hex }.count == 1)
    #expect(!fm.fileExists(atPath: spool.directory.path))
    #expect(!fm.fileExists(atPath: WoWStorageUpdate.marker(in: root).path))
    #expect(fm.fileExists(atPath: live.appendingPathComponent("data.001").path))
    let keys = try #require(try StoredKeys.load(live))
    #expect(items.allSatisfy { keys.contains($0.key) })
    #expect(try !CASC.inspectStructure(live, checkOverlaps: true).isDamaged)
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil), arguments: [false, true])
func recoverCancelledLegacyWoWUpdateWithoutDownloading(corrupt: Bool) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let storage = try existingWoWStorage(root)
    let blob = wowBlob(4), item = wowItem(blob)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: storage, allowExisting: true, verifying: nil, owner: "wow")
    try writer!.append(key: item.key, blob: blob, fullKey: false)
    writer = nil
    #expect(throws: LaunchError.self) { try WoWStorageUpdate.launchLock(root: root).release() }
    if corrupt {
        let arc = storage.appendingPathComponent("data.001")
        var data = try Data(contentsOf: arc)
        data[data.count - 1] ^= 0xFF
        try data.write(to: arc)
        let baseline = try WoWStorageUpdate.Baseline(root: root, storage: storage)
        #expect(throws: (any Error).self) { try GameLauncher.recoverWoWUpdate(at: root) }
        try baseline.validate(root: root, storage: storage)
        #expect(fm.fileExists(atPath: storage.appendingPathComponent(CASCStorageWriter.journalName).path))
    } else {
        try GameLauncher.recoverWoWUpdate(at: root)
        try WoWStorageUpdate.launchLock(root: root).release()
        #expect(try StoredKeys.load(storage)?.contains(item.key) == true)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent(".build.info").path))
        #expect(try !CASC.inspectStructure(storage, checkOverlaps: true).isDamaged)
    }
}

@Test func stagingRefusesForeignFilesAndSymlinks() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    let spool = WoWDownloadSpool(storage: live, key: "wow")
    let lock = try spool.acquire(storage: live)
    defer { lock.release() }
    let foreign = spool.directory.appendingPathComponent("data.000")
    try fm.createSymbolicLink(at: foreign, withDestinationURL: live.appendingPathComponent("data.000"))
    #expect(throws: UpdateError.self) { try spool.validateFiles() }
    #expect(throws: UpdateError.self) { try spool.removeIfOwned() }
    #expect(fm.fileExists(atPath: live.appendingPathComponent("data.000").path))
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil))
func interruptedWoWStorageCommitCanFinishOfflineEvenWithPublishedIndexes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    let blob = wowBlob(9), item = wowItem(blob)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: live, allowExisting: true, verifying: nil, owner: "wow")
    try writer!.append(key: item.key, blob: blob, fullKey: false)
    let journal = live.appendingPathComponent(CASCStorageWriter.journalName)
    let owners = live.appendingPathComponent(CASCStorageWriter.ownersName)
    let receipt = try Data(contentsOf: journal), owner = try Data(contentsOf: owners)
    try WoWStorageUpdate.begin(.storage, owner: "wow", root: root)
    try writer!.finish()
    writer = nil
    // Crash window after publishing data/indexes, before unlinking the journal.
    try receipt.write(to: journal)
    try owner.write(to: owners)
    try GameLauncher.recoverWoWUpdate(at: root)
    #expect(try StoredKeys.load(live)?.contains(item.key) == true)
    #expect(try !CASC.inspectStructure(live, checkOverlaps: true).isDamaged)
    try WoWStorageUpdate.launchLock(root: root).release()

    // A crash before the first append or after finish() needs only validation.
    try WoWStorageUpdate.begin(.storage, owner: "wow", root: root)
    try GameLauncher.recoverWoWUpdate(at: root)
    try WoWStorageUpdate.launchLock(root: root).release()
}

@Test func interruptedWoWLooseFilesRequireTheOwnerToFinishAcrossRetries() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try existingWoWStorage(root)
    try WoWStorageUpdate.begin(.files, owner: "wow", root: root)
    try WoWStorageUpdate.begin(.storage, owner: "wow", root: root)
    #expect(throws: LaunchError.self) { try GameLauncher.recoverWoWUpdate(at: root) }
    #expect(throws: LaunchError.self) { try WoWStorageUpdate.launchLock(root: root).release() }
    #expect(throws: LaunchError.self) { try WoWStorageUpdate.begin(.files, owner: "wowf", root: root) }
    #expect(try WoWStorageUpdate.unfinishedOwner(in: root) == "wow")
}

@Test func retiredSpoolArchiveKeepsLaterJournaledObjectsOnRetry() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    let spool = WoWDownloadSpool(storage: live, key: "wow")
    var gate: StorageLock? = try spool.acquire(storage: live)
    let a = wowBlob(12), b = wowBlob(13)
    let ia = wowItem(a), ib = wowItem(b)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: spool.directory)
    try writer!.append(key: ia.key, blob: a, fullKey: false)
    try writer!.append(key: ib.key, blob: b, fullKey: false)
    try writer!.sealSpool()
    writer = nil
    let journal = spool.directory.appendingPathComponent(CASCStorageWriter.journalName)
    var records = try Data(contentsOf: journal)
    let second = 16 + CASCStorageWriter.journalRecordSize
    records[second + 16] = 1
    let off = UInt64(CASC.segmentHeadersSize).littleEndian
    Swift.withUnsafeBytes(of: off) { records.replaceSubrange((second + 18)..<(second + 26), with: $0) }
    let archive = CASC.segmentHeaders(baseKey: Data(records.prefix(16)), archive: 1).data
        + CASC.entryHeader(encodedKey: ib.key.data, blobSize: b.count, archive: 1, offset: UInt64(CASC.segmentHeadersSize), fullKey: false) + b
    try archive.write(to: spool.directory.appendingPathComponent("data.001"))
    try records.write(to: journal)
    try FileManager.default.removeItem(at: spool.directory.appendingPathComponent("data.000"))
    gate?.release()
    gate = try spool.acquire(storage: live)
    defer { gate?.release() }
    let resumed = try CASCStorageWriter(directory: spool.directory, allowExisting: false, verifying: nil, journalItems: [ia, ib])
    #expect(resumed.contains(ib.key))
    #expect(!resumed.contains(ia.key))
    #expect(try resumed.stagedBytes(for: [ia, ib], excluding: [ia.key]) == ib.size + UInt64(CASC.headerSize))
}

@Test func sameSizeChangeInvalidatesWoWPlanBeforeCommit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    let before = try WoWStorageUpdate.Baseline(root: root, storage: live)
    let file = live.appendingPathComponent(CASC.indexFileName(bucket: 0, version: 1))
    try Data(contentsOf: file).write(to: file, options: .atomic)
    #expect(throws: UpdateError.self) { try before.validate(root: root, storage: live) }
}

@Test func separateLooseInstallCannotFinishAnotherRootsInterruptedCommit() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let root = base.appendingPathComponent("One"), other = base.appendingPathComponent("Two")
    let live = try existingWoWStorage(root)
    try fm.createDirectory(at: other.appendingPathComponent("Data"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: other.appendingPathComponent("Data/data"), withDestinationURL: live)
    try WoWStorageUpdate.begin(.files, owner: "wow", root: root)
    #expect(throws: LaunchError.self) { try WoWStorageUpdate.begin(.storage, owner: "wow", root: other) }
    #expect(throws: LaunchError.self) { try WoWStorageUpdate.checkOwner(
        ProductInstall(uid: "wow", productCode: "wow", installPath: other.path), root: other, directory: live) }
    #expect(try WoWStorageUpdate.unfinishedOwner(in: root) == "wow")
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil), arguments: [false, true])
func offlineRepairDiscardsOnlyAnUnpublishedStagedWrite(rollover: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    try WoWStorageUpdate.begin(.storage, owner: "wow", root: root)
    let blob = wowBlob(4), item = wowItem(blob)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: live, allowExisting: true, verifying: nil, owner: "wow")
    try writer!.append(key: item.key, blob: blob, fullKey: false)
    writer = nil
    let journal = live.appendingPathComponent(CASCStorageWriter.journalName)
    let receipt = try Data(contentsOf: journal)
    let archive = live.appendingPathComponent("data.001")
    let prior = try Data(contentsOf: archive)
    if rollover {
        let headers = CASC.segmentHeaders(baseKey: receipt.prefix(16), archive: 2).data
        try (headers + Data(repeating: 1, count: 15)).write(to: live.appendingPathComponent("data.002"))
    } else {
        try (prior + Data(repeating: 1, count: 15)).write(to: archive)
    }
    try (receipt + Data(repeating: 7, count: 8)).write(to: journal)
    try GameLauncher.recoverWoWUpdate(at: root)
    #expect(try Data(contentsOf: archive) == prior)
    #expect(!FileManager.default.fileExists(atPath: live.appendingPathComponent("data.002").path))
    #expect(try StoredKeys.load(live)?.contains(item.key) == true)
    #expect(try !CASC.inspectStructure(live, checkOverlaps: true).isDamaged)
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil))
func offlineRepairPreservesAnUnjournaledTailReferencedByAnIndex() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    try WoWStorageUpdate.begin(.storage, owner: "wow", root: root)
    let blob = wowBlob(4), item = wowItem(blob)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: live, allowExisting: true, verifying: nil, owner: "wow")
    try writer!.append(key: item.key, blob: blob, fullKey: false)
    writer = nil
    let arc = live.appendingPathComponent("data.001")
    let data = try Data(contentsOf: arc)
    let tail = Data(repeating: 3, count: 100)
    try (data + tail).write(to: arc)
    let key = wowItem(wowBlob(9)).key.prefix9
    let version = CASC.indexFileName(bucket: key.bucket, version: 2)
    let entry = CASC.IndexEntry(key: key.data, archive: 1, offset: UInt64(data.count), size: UInt32(tail.count))
    try CASC.indexFile(bucket: key.bucket, entries: [entry]).write(to: live.appendingPathComponent(version))
    #expect(throws: UpdateError.self) { try GameLauncher.recoverWoWUpdate(at: root) }
    #expect(try Data(contentsOf: arc) == data + tail)
    #expect(try WoWStorageUpdate.unfinishedOwner(in: root) == "wow")
}

@Test func updateValidatesLegacyJournalObjectsDroppedByTheNewBuild() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let live = try existingWoWStorage(root)
    let blob = wowBlob(4), item = wowItem(blob)
    var writer: CASCStorageWriter? = try CASCStorageWriter(directory: live, allowExisting: true, verifying: nil, owner: "wow")
    try writer!.append(key: item.key, blob: blob, fullKey: false)
    writer = nil
    let arc = live.appendingPathComponent("data.001")
    var bytes = try Data(contentsOf: arc)
    bytes[bytes.count - 1] ^= 0x80
    try bytes.write(to: arc)
    let baseline = try WoWStorageUpdate.Baseline(root: root, storage: live)
    #expect(throws: (any Error).self) {
        try CASCStorageWriter(directory: live, allowExisting: true, verifying: nil, owner: "wow",
                              journalItems: [], durableStart: true)
    }
    try baseline.validate(root: root, storage: live)
    #expect(try StoredKeys.load(live)?.contains(item.key) == false)
}

/// Copy and ad-hoc sign the system sleeper so proc_pidpath identifies this
/// disposable WoW bundle. A symlink would identify /bin/sleep instead.
private func startSiblingClient(in root: URL) throws -> Process {
    let exe = root.appendingPathComponent("_forever_/World of Warcraft.app/Contents/MacOS/World of Warcraft")
    let fm = FileManager.default
    try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: exe)
    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["--force", "--sign", "-", exe.path]
    try sign.run()
    sign.waitUntilExit()
    try #require(sign.terminationStatus == 0)
    let child = Process()
    child.executableURL = exe
    child.arguments = ["45"]
    try child.run()
    return child
}

@Test(.enabled(if: (try? BattleNet.ensureNotRunning()) != nil))
func explicitWoWResumeStagesUnderALiveSiblingAndAppliesOnExit() async throws {
    let server = try DownloadServer()
    defer { server.stop() }
    let root = server.directory.appendingPathComponent("Shared")
    let live = try existingWoWStorage(root)
    let baseline = try WoWStorageUpdate.Baseline(root: root, storage: live)
    let blob = wowBlob(2), item = wowItem(blob)
    let fixtures = server.directory.appendingPathComponent("fixtures")
    try FileManager.default.createDirectory(at: fixtures, withIntermediateDirectories: true)
    try blob.write(to: fixtures.appendingPathComponent(item.key.hex))
    try Data().write(to: server.directory.appendingPathComponent("release"))
    let client = server.client(["fixtures"])
    defer { client.session.invalidateAndCancel() }
    let (installer, plan) = try makeWoWPlan(root, client: client, items: [item])
    let sibling = try startSiblingClient(in: root)
    defer { if sibling.isRunning { sibling.terminate() } }
    func run(_ events: AsyncStream<UpdateProgress.Stage>.Continuation) async throws {
        defer { events.finish() }
        try await WoWStorageUpdate.$allowsWaiting.withValue(true) {
            try await installer.apply(plan) { if let stage = $0.stage { events.yield(stage) } }
        }
    }
    let (stages, events) = AsyncStream<UpdateProgress.Stage>.makeStream()
    let first = Task { try await run(events) }
    defer { first.cancel() }
    var seen = stages.makeAsyncIterator()
    #expect(await seen.next() == .waitingForGame)
    try baseline.validate(root: root, storage: live)
    try WoWStorageUpdate.launchLock(root: root).release()
    // Quit Waypoint while the client remains open; the staged blob survives.
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    let requests = try server.requests().count
    #expect(requests == 1)
    let (nextStages, nextEvents) = AsyncStream<UpdateProgress.Stage>.makeStream()
    let restored = Task { try await run(nextEvents) }
    defer { restored.cancel() }
    var afterRestore = nextStages.makeAsyncIterator()
    #expect(await afterRestore.next() == .waitingForGame)
    try baseline.validate(root: root, storage: live)
    // Launch Services can hold the spawn gate longer than one second.
    let handoff = try WoWStorageUpdate.launchLock(root: root)
    defer { handoff.release() }
    sibling.terminate()
    try await Task.sleep(for: .milliseconds(1200))
    try baseline.validate(root: root, storage: live)
    handoff.release()
    try await restored.value
    #expect(try server.requests().count == requests)
    #expect(try StoredKeys.load(live)?.contains(item.key) == true)
    #expect(try !CASC.inspectStructure(live, checkOverlaps: true).isDamaged)
}

@Test @MainActor func onlyExplicitGameplayResumeSurvivesQuitAndManualPauseRevokesIt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DownloadStore(directory: root)
    let install = ProductInstall(uid: "wow", productCode: "wow", installPath: root.path)
    let request = DownloadRequest(kind: .update, install: install)
    let (running, events) = AsyncStream<Bool>.makeStream()
    var began = running.makeAsyncIterator()
    var queue: DownloadQueue? = DownloadQueue(store: store) { _, _ in
        events.yield(WoWStorageUpdate.allowsWaiting)
        try await Task.sleep(for: .seconds(30))
    }
    try queue!.enqueue(request)
    let first = Task { [q = queue!] in await q.run(key: request.key) }
    #expect(await began.next() == false)
    queue!.pauseForGameplay()
    #expect(await first.value == .paused)
    #expect(try store.read(store.file(for: request.key)).continuesDuringGameplay != true)
    #expect(queue!.jobs[request.key]!.enableGameplayContinuation())
    let second = Task { [q = queue!] in await q.run(key: request.key) }
    #expect(await began.next() == true)
    queue!.pauseForGameplay()
    #expect(queue!.jobs[request.key]!.state == .running)
    try await queue!.pauseAll()
    #expect(await second.value == .paused)
    queue = nil
    var restored: DownloadQueue? = DownloadQueue(store: store)
    #expect(restored!.jobs[request.key]?.pendingGameplayRestore == true)
    restored!.jobs[request.key]?.pauseByPerson()
    restored = nil
    let paused = DownloadQueue(store: store)
    #expect(paused.jobs[request.key]?.pendingGameplayRestore == false)
}

@Test @MainActor func allWoWPlayActionsWaitForPublicationIncludingAnInFlightLaunch() async throws {
    let gate = WoWPlayGate()
    let (release, latch) = AsyncStream<Void>.makeStream()
    let (launching, start) = AsyncStream<Void>.makeStream()
    var began = launching.makeAsyncIterator()
    let earlierPlay = Task {
        try await gate.launch {
            start.yield()
            for await _ in release {}
            return 1
        }
    }
    await began.next()
    let fail: @Sendable () async throws -> Void = { throw CancellationError() }
    let write = Task { try await gate.whileApplying(fail) }
    let deadline = ContinuousClock.now + .seconds(5)
    while !gate.isApplying && ContinuousClock.now < deadline { await Task.yield() }
    #expect(gate.isApplying)
    await #expect(throws: LaunchError.self) { try await gate.launch { 2 } }
    write.cancel()
    await #expect(throws: CancellationError.self) { try await write.value }
    #expect(!gate.isApplying)
    latch.finish()
    #expect(try await earlierPlay.value == 1)
    await #expect(throws: CancellationError.self) { try await gate.whileApplying(fail) }
    #expect(!gate.isApplying)
    #expect(try await gate.launch { 3 } == 3)
}

@Test func queuedGameplayUpdateRefusesToReplaceANewerBuild() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var install = ProductInstall(uid: "wow", productCode: "wow", installPath: root.path)
    install.buildConfig = "old"
    install.region = "eu"
    let request = DownloadRequest(kind: .update, install: install, target: ProductVersion(
        region: "eu", buildConfig: "target", cdnConfig: "cdn", buildID: 2, name: "2.0"))
    for build in ["old", "newer", "target"] {
        try Data("Branch!STRING:0|Active!DEC:1|Build Key!HEX:16|Product!STRING:0|Tags!STRING:0\neu|1|\(build)|wow|OSX deDE text\n".utf8)
            .write(to: root.appendingPathComponent(".build.info"))
        switch build {
        case "old": #expect(try request.needsQueuedUpdate())
        case "newer": #expect(throws: UpdateError.self) { try request.needsQueuedUpdate() }
        default:
            #expect(try !request.needsQueuedUpdate())
            _ = try existingWoWStorage(root)
            try WoWStorageUpdate.begin(.files, owner: "wow", root: root)
            #expect(try request.needsQueuedUpdate())
        }
    }
}
