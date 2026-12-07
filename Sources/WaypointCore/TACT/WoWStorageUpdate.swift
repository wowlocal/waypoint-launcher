import CryptoKit
import Darwin
import Foundation

/// All editions using this physical CASC directory share a launch/commit gate,
/// including installs whose Data folders are symlinks. flock follows the inode.
enum WoWStorageUpdate {
    @TaskLocal static var allowsWaiting = false
    @TaskLocal static var validateDestination: (@Sendable () throws -> Void)?
    @TaskLocal static var playGate: WoWPlayGate?

    static func whileApplying(_ operation: () async throws -> Void) async throws {
        if let playGate { try await playGate.whileApplying(operation) }
        else { try await operation() }
    }

    static func storage(in root: URL) -> URL {
        root.appendingPathComponent("Data/data", isDirectory: true).resolvingSymlinksInPath()
    }

    static func marker(in root: URL) -> URL {
        storage(in: root).appendingPathComponent(".waypoint-applying")
    }

    enum Phase: String, Codable { case storage, files }
    struct Location: Codable, Equatable, Sendable {
        let volume: String
        let inode: ino_t
        init(_ url: URL) throws {
            var info = stat()
            guard stat(url.path, &info) == 0 else { throw UpdateError.storageChanged }
            inode = info.st_ino
            volume = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
                ?? RunningProcesses.kernelPath(of: url) ?? url.standardizedFileURL.path
        }
    }
    private struct Intent: Codable {
        let owner: String
        let phase: Phase
        let location: Location
    }

    private static func intent(in root: URL) throws -> Intent? {
        let path = marker(in: root)
        let fd = open(path.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw UpdateError.unsafePath(path.path)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size < 8192,
              let data = try file.read(upToCount: 8192), let value = try? JSONDecoder().decode(Intent.self, from: data),
              !value.owner.isEmpty else { throw UpdateError.unfinishedStorage(path.path) }
        return value
    }

    static func unfinishedOwner(in root: URL) throws -> String? { try intent(in: root)?.owner }

    static func begin(_ phase: Phase, owner: String, root: URL) throws {
        if let prior = try intent(in: root) {
            guard prior.owner == owner, try prior.location == Location(root) else { throw interrupted(prior.owner) }
            // Once loose files may have changed, a retry cannot re-enable
            // offline storage-only recovery until the build has been recorded.
            if prior.phase == .files || prior.phase == phase { return }
        }
        let file = marker(in: root)
        let record = try Intent(owner: owner, phase: phase, location: Location(root))
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
        try synchronize(file)
        try synchronize(file.deletingLastPathComponent(), directory: true)
    }

    static func clearMarker(in root: URL) throws {
        let file = marker(in: root)
        try FileManager.default.removeItem(at: file)
        try synchronize(file.deletingLastPathComponent(), directory: true)
    }

    /// Persist renames, including newly created ancestor directories.
    static func syncDirectories(for files: [URL], under root: URL) throws {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        var dirs = Set<String>()
        for file in files {
            var directory = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            // A deletion's parent may already be gone after a crash.
            directory = InstallVolume.nearestExisting(directory)
            while dirs.insert(directory.path).inserted, directory.path.hasPrefix(base + "/") {
                directory.deleteLastPathComponent()
            }
        }
        for path in dirs.sorted(by: { $0.count > $1.count }) {
            try synchronize(URL(fileURLWithPath: path), directory: true)
        }
    }

    static func synchronize(_ url: URL, directory: Bool = false) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        if !directory, fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func lock(root: URL, creating: Bool = false) throws -> StorageLock {
        let directory = storage(in: root).deletingLastPathComponent()
        if creating { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return try StorageLock(FileManager.default.fileExists(atPath: directory.path) ? directory : root, required: true)
    }

    static func launchLock(root: URL) throws -> StorageLock {
        let lock = try lock(root: root)
        let directory = storage(in: root)
        if let prior = try intent(in: root) {
            if prior.phase == .storage { throw LaunchError.recoverableWoWUpdate }
            throw interrupted(prior.owner)
        }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(CASCStorageWriter.journalName).path) {
            if CASCStorageWriter.hasUnfinishedUpdate(directory), let owners = CASCStorageWriter.unfinishedOwners(directory),
               owners.count == 1 { throw LaunchError.recoverableWoWUpdate }
            throw interrupted(CASCStorageWriter.unfinishedOwners(directory)?.first)
        }
        return lock
    }

    static func recover(_ root: URL) throws {
        let gate = try lock(root: root)
        defer { gate.release() }
        let prior = try intent(in: root)
        if let prior, prior.phase == .files { throw interrupted(prior.owner) }
        let directory = storage(in: root)
        let live = try StorageLock(directory, required: true)
        defer { live.release() }
        try ensureIdle(root: root)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(CASCStorageWriter.journalName).path) {
            guard let owners = CASCStorageWriter.unfinishedOwners(directory), owners.count == 1,
                  prior == nil || prior?.owner == owners[0], GameCatalog.family(for: owners[0]) == .worldOfWarcraft else {
                throw UpdateError.unfinishedStorage(directory.path)
            }
            try CASCStorageWriter.finishInterruptedUpdate(in: directory, owner: owners[0], staged: prior?.phase == .storage, holding: live) {
                try ensureIdle(root: root)
                try begin(.storage, owner: owners[0], root: root)
            }
        }
        // No journal: the storage-phase commit either hadn't started or had
        // already published all buckets. No loose file can have changed yet.
        let structure = try CASC.inspectStructure(directory, checkOverlaps: false)
        guard try CASC.scanStorage(directory) != nil, !structure.blocksWriting,
              structure.unindexedHeaderSlots.isEmpty else {
            throw UpdateError.storageUnrepairable(directory.path)
        }
        if try intent(in: root) != nil { try clearMarker(in: root) }
        Log.notice(.install, "interrupted_wow_update_recovered", nil, ["path": root.path])
    }

    static func checkOwner(_ install: ProductInstall, root: URL, directory: URL) throws {
        if let prior = try intent(in: root) {
            guard prior.owner == install.productCode, try Location(root) == prior.location else { throw interrupted(prior.owner) }
        }
        if let owners = CASCStorageWriter.unfinishedOwners(directory), !owners.isEmpty, !owners.contains(install.productCode) {
            throw interrupted(owners.first)
        }
    }

    static func interrupted(_ owner: String?) -> LaunchError {
        .unfinishedUpdate(owner.flatMap { InstallableProduct.forProduct($0)?.displayName } ?? "World of Warcraft")
    }

    /// The client uses its own location to find Data. Two independently named
    /// roots can point at the same store. Only resolve paths for actual WoW clients.
    private static func gameMatcher(root: URL) -> @Sendable (pid_t, String) -> Bool {
        let directory = RunningProcesses.kernelPath(of: storage(in: root))
        let prefix = (RunningProcesses.kernelPath(of: root) ?? root.resolvingSymlinksInPath().path) + "/"
        return { pid, path in
            if pid != getpid(), path.hasPrefix(prefix) { return true }
            guard path.contains("World of Warcraft"), let bundle = path.range(of: ".app/Contents/MacOS/") else { return false }
            let flavor = URL(fileURLWithPath: String(path[..<bundle.lowerBound])).deletingLastPathComponent()
            return directory != nil && RunningProcesses.kernelPath(of: storage(in: flavor.deletingLastPathComponent())) == directory
        }
    }

    static func ensureIdle(root: URL) throws {
        let matches = gameMatcher(root: root)
        if RunningProcesses.executables().contains(where: { matches($0.pid, $0.path) }) { throw UpdateError.gameRunning }
        try BattleNet.ensureNotRunning()
    }

    /// The existing process exit observer also handles PID reuse and exec.
    /// No polling or storage lock while a client is running.
    static func waitUntilIdle(root: URL, waiting: @Sendable () -> Void) async throws {
        let game = gameMatcher(root: root)
        let blocks: @Sendable (pid_t, String) -> Bool = { game($0, $1) || BattleNet.kind(ofExecutable: $1) != nil }
        let first: @Sendable () -> pid_t? = { RunningProcesses.executables().first { blocks($0.pid, $0.path) }?.pid }
        guard first() != nil else { return }
        waiting()
        try await BattleNet.ExitWait.wait(firstBlocker: first, stillBlocks: { pid in
            RunningProcesses.executablePath(of: pid).map { blocks(pid, $0) } ?? false
        })
    }

    /// A busy flock has no exit notification: its owner can be a CLI or a
    /// short-lived launch. Back off only while this requested job contends.
    /// If a client is holding up publication, sleep on its exit instead.
    static func acquireWhenAvailable(root: URL, progress: @Sendable () -> Void,
                                     acquire: () throws -> StorageLock) async throws -> StorageLock {
        var delay = 100
        while true {
            try Task.checkCancellation()
            try validateDestination?()
            do { return try acquire() }
            catch UpdateError.storageBusy {
                progress()
                try await waitUntilIdle(root: root, waiting: {})
                try await Task.sleep(for: .milliseconds(delay))
                delay = min(delay * 2, 2000)
            }
        }
    }

    /// Recheck after acquiring the same gate used by launch. A new client
    /// might have started just as the previously observed one exited.
    static func publish(root: URL, waiting: @Sendable () -> Void,
                        operation: () async throws -> Void) async throws {
        while true {
            if allowsWaiting { try await waitUntilIdle(root: root, waiting: waiting) }
            try Task.checkCancellation()
            var started = false
            do {
                try await whileApplying {
                    try Task.checkCancellation()
                    try validateDestination?()
                    let gate = try lock(root: root)
                    defer { gate.release() }
                    try ensureIdle(root: root)
                    started = true
                    try await operation()
                }
                return
            } catch UpdateError.storageBusy where allowsWaiting && !started {
                waiting()
                let available = try await acquireWhenAvailable(root: root, progress: {}) { try lock(root: root) }
                available.release()
            } catch UpdateError.gameRunning where allowsWaiting && !started {
                continue
            } catch UpdateError.battleNetRunning where allowsWaiting && !started {
                continue
            }
        }
    }

    struct Baseline: Sendable, Equatable {
        private struct Stamp: Sendable, Equatable {
            var device: dev_t
            var inode: ino_t
            var size: off_t
            var seconds: Int
            var nanos: Int
            init(_ file: URL) throws {
                var info = stat()
                guard stat(file.path, &info) == 0 else { throw UpdateError.storageChanged }
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                seconds = info.st_mtimespec.tv_sec
                nanos = info.st_mtimespec.tv_nsec
            }
        }
        private let buildInfo: Data?
        private let shmem: Data?
        private let versions: [UInt32]?
        private let files: [Stamp?]

        init(root: URL, storage: URL) throws {
            let url = root.appendingPathComponent(".build.info")
            buildInfo = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            let state = try CASC.scanStorage(storage)
            let shared = storage.appendingPathComponent("shmem")
            shmem = FileManager.default.fileExists(atPath: shared.path) ? try Data(contentsOf: shared) : nil
            versions = state?.versions
            var stamps: [Stamp?] = []
            if let state {
                for (bucket, version) in state.versions.enumerated() {
                    try stamps.append(Stamp(storage.appendingPathComponent(CASC.indexFileName(bucket: bucket, version: version))))
                }
                for n in state.archiveSizes.indices {
                    let file = storage.appendingPathComponent(String(format: "data.%03d", n))
                    try stamps.append(FileManager.default.fileExists(atPath: file.path) ? Stamp(file) : nil)
                }
            }
            files = stamps
        }

        func validate(root: URL, storage: URL) throws {
            guard try self == Baseline(root: root, storage: storage) else { throw UpdateError.storageBaselineChanged }
        }
    }
}

/// Reserved download area beside Data/data. Only directories created for this
/// format and files written by the spool writer may be reopened or removed.
struct WoWDownloadSpool {
    static let directoryName = ".waypoint-casc-staging"
    let parent: URL
    let directory: URL
    private let signature = Data("Waypoint CASC download spool 1\n".utf8)

    init(storage: URL, key: String) {
        parent = storage.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent(Self.directoryName)
        let identity = storage.resolvingSymlinksInPath().lastPathComponent + "\0" + key
        let name = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        directory = parent.appendingPathComponent(name)
    }

    private func checkedDirectory(_ url: URL, create: Bool) throws -> Bool {
        var info = stat()
        if create, mkdir(url.path, 0o700) != 0, errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if lstat(url.path, &info) != 0 {
            if !create && errno == ENOENT { return false }
            throw UpdateError.unsafePath(url.path)
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else { throw UpdateError.unsafePath(url.path) }
        return true
    }

    func acquire(storage: URL) throws -> StorageLock {
        _ = try checkedDirectory(parent, create: true)
        let lock = try StorageLock(parent, required: true)
        let created = mkdir(directory.path, 0o700) == 0
        if !created, errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = try checkedDirectory(directory, create: false)
        var a = stat(), b = stat()
        guard stat(storage.path, &a) == 0, stat(directory.path, &b) == 0, a.st_dev == b.st_dev else {
            throw UpdateError.unsafePath(directory.path)
        }
        // A crash can leave an empty, unsigned directory between mkdir and
        // writing the signature. It contains no foreign data to displace.
        if try created || FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty { try signature.write(to: directory.appendingPathComponent(".format"), options: .withoutOverwriting) }
        do {
            try validateFiles()
        } catch {
            // Preserve a recognized but unusable spool, including unexpected
            // files. Never rename an unsigned collision or follow a link.
            try validateSignature()
            let kept = parent.appendingPathComponent("preserved-" + UUID().uuidString)
            try FileManager.default.moveItem(at: directory, to: kept)
            _ = try checkedDirectory(directory, create: true)
            try signature.write(to: directory.appendingPathComponent(".format"), options: .withoutOverwriting)
            Log.warning(.install, "spool_preserved", nil, ["path": kept.path])
        }
        let journal = directory.appendingPathComponent(CASCStorageWriter.journalName)
        if FileManager.default.fileExists(atPath: journal.path) {
            let saved = try Data(contentsOf: journal, options: .mappedIfSafe)
            let remaining = CASCStorageWriter.remainingSpoolJournal(saved, in: directory)
            if remaining.count != saved.count { try remaining.write(to: journal, options: .atomic) }
        }
        return lock
    }

    func validateFiles() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
            let url = directory.appendingPathComponent(name)
            var info = stat()
            guard name == ".format" || name == ".DS_Store" || name.hasPrefix("._") || name == CASCStorageWriter.journalName || name.wholeMatch(of: /data\.\d{3,4}/) != nil,
                  lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid()
            else { throw UpdateError.unsafePath(url.path) }
            if name == ".format", info.st_size != signature.count { throw UpdateError.unsafePath(url.path) }
        }
        try validateSignature()
    }

    private func validateSignature() throws {
        let marker = directory.appendingPathComponent(".format")
        var info = stat()
        guard lstat(marker.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == signature.count,
              info.st_uid == geteuid(), info.st_nlink == 1, try Data(contentsOf: marker) == signature else {
            throw UpdateError.unsafePath(directory.path)
        }
    }

    func exists() throws -> Bool {
        guard try checkedDirectory(parent, create: false), try checkedDirectory(directory, create: false) else { return false }
        try validateFiles()
        return true
    }

    /// The common lock also excludes a downloader for an edition that hasn't
    /// created its own spool yet. Never create staging merely to inspect it.
    func lockExistingParent() throws -> StorageLock? {
        try checkedDirectory(parent, create: false) ? StorageLock(parent, required: true) : nil
    }

    func removeIfOwned() throws {
        guard try exists() else { return }
        try FileManager.default.removeItem(at: directory)
    }
}
