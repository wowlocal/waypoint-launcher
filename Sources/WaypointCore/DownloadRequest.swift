import Foundation

/// The durable intent of a job. Plans, closures and network tasks are rebuilt
/// from this after a restart; verified staged files remain the source of truth.
public struct DownloadRequest: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case install, update, languages }

    public var kind: Kind
    public var install: ProductInstall
    /// Snapshot for installs, including products missing from the offline catalog.
    public var product: InstallableProduct?
    public var target: ProductVersion?
    public var languages: GameLanguages?
    public var verify: Bool
    /// The drive the game goes to, when it's not the startup disk: never
    /// another one mounted under its name. Nil in requests saved before.
    public var volumeUUID: String?
    public var key: String { install.key }
    public var canStageDuringGameplay: Bool {
        kind == .update && !verify && install.platform == .macOS && GameCatalog.family(for: install.productCode) == .worldOfWarcraft
    }
    public var category: Diagnostics.Category { kind == .install ? .install : .gameUpdate }

    public init(kind: Kind, install: ProductInstall, product: InstallableProduct? = nil,
                target: ProductVersion? = nil, languages: GameLanguages? = nil, verify: Bool = false) {
        self.kind = kind
        self.install = install
        self.product = product
        self.target = target
        self.languages = languages
        self.verify = verify
    }

    /// Fails with “Connect “T7” to continue.” while the game's drive isn't
    /// connected, and when it goes away during the download: Resume
    /// continues once it's back.
    public func perform(progress: @escaping DownloadJob.Progress) async throws {
        try InstallVolume.ensureConnected(install.installPath, volumeUUID: volumeUUID)
        do {
            if WoWStorageUpdate.allowsWaiting && canStageDuringGameplay {
                let root = URL(fileURLWithPath: install.installPath)
                let original = try WoWStorageUpdate.Location(WoWStorageUpdate.storage(in: root))
                try await WoWStorageUpdate.$validateDestination.withValue({
                    try InstallVolume.ensureConnected(install.installPath, volumeUUID: volumeUUID)
                    guard try original == WoWStorageUpdate.Location(WoWStorageUpdate.storage(in: root)) else { throw UpdateError.storageChanged }
                }) {
                    try await performGameplayUpdate(progress: progress)
                }
            } else {
                try await performOnConnectedDrive(progress: progress)
            }
        } catch {
            // Ejected or unplugged: say so, rather than the error the write
            // ran into. A pause stays a pause.
            if !Task.isCancelled, let drive = InstallVolume.missingDrive(for: install.installPath) {
                throw UpdateError.driveNotConnected(drive)
            }
            throw error
        }
    }

    private func performGameplayUpdate(progress: @escaping DownloadJob.Progress) async throws {
        let root = URL(fileURLWithPath: install.installPath)
        let waiting: @Sendable () -> Void = {
            progress(UpdateProgress(completedBytes: 0, totalBytes: 0, completedFiles: 0, totalFiles: 0, stage: .waitingForGame))
        }
        while true {
            try Task.checkCancellation()
            try WoWStorageUpdate.validateDestination?()
            guard try needsQueuedUpdate() else { return }
            do {
                try await performOnConnectedDrive(progress: progress)
                return
            } catch UpdateError.gameRunning {
                try await WoWStorageUpdate.waitUntilIdle(root: root, waiting: waiting)
            } catch UpdateError.battleNetRunning {
                waiting()
                try await BattleNet.ExitWait.waitForBattleNet()
            } catch UpdateError.storageBaselineChanged {
                // Only retry a genuinely changed snapshot, after the client exits.
                guard !FileManager.default.fileExists(atPath: WoWStorageUpdate.marker(in: root).path) else { throw UpdateError.storageChanged }
                try await WoWStorageUpdate.waitUntilIdle(root: root, waiting: waiting)
            }
        }
    }

    private func performOnConnectedDrive(progress: @escaping DownloadJob.Progress) async throws {
        try BattleNet.ensureNotRunning()
        switch kind {
        case .install:
            guard let product, product.uid == install.uid, product.productCode == install.productCode,
                  let region = install.region.flatMap(Region.init(rawValue:)) else {
                throw TACTError.malformed("unfinished install request")
            }
            try await ProductCatalog.shared.validateDownload(product, region: region, platform: install.platform)
            let installer = GameInstaller(product: product, folder: URL(fileURLWithPath: install.installPath),
                                          region: region, languages: install.languages, platform: install.platform)
            let plan = try await installer.plan()
            try await installer.apply(plan, progress: progress)
            Log.notice(.install, "finished", nil, ["uid": install.uid, "version": plan.version, "path": install.installPath])
        case .update, .languages:
            let updater = GameUpdate(install: install)
            // Verifying reads every file first: the row shows how far it got.
            let plan = try await updater.plan(target: target, verify: verify, languages: languages,
                                              checking: verify ? progress : nil)
            if kind == .languages || !plan.isEmpty || plan.target.buildConfig != install.buildConfig {
                try await updater.apply(plan, progress: progress)
            } else {
                // Up to date and nothing to download: still give the game the
                // index-file room an older Waypoint may have left out, which
                // is what makes "Verify Files" fix such an install (issue #3).
                if case .casc = plan, install.platform == .macOS, GameCatalog.family(for: install.productCode) == .worldOfWarcraft {
                    try await WoWStorageUpdate.publish(root: URL(fileURLWithPath: install.installPath), waiting: {
                        progress(UpdateProgress(completedBytes: 0, totalBytes: 0, completedFiles: 0, totalFiles: 0, stage: .waitingForGame))
                    }) { _ = try updater.repairIndexes(plan, holdingWoWGate: true) }
                } else { try updater.repairIndexes(plan) }
            }
        }
    }
    /// Battle.net can update the same edition while Waypoint is quit. Never
    /// replay an old queued build over a different published build.
    func needsQueuedUpdate() throws -> Bool {
        let root = URL(fileURLWithPath: install.installPath)
        let file = root.appendingPathComponent(".build.info")
        guard let target, FileManager.default.fileExists(atPath: file.path) else { return true }
        let rows = BPSV(try String(contentsOf: file, encoding: .utf8)).rows
        let builds = Set(rows.filter { row in
            row["Active"] == "1" && row["Product"] == install.productCode
                && (install.region == nil || row["Branch"]?.lowercased() == install.region?.lowercased())
        }.compactMap { $0["Build Key"]?.lowercased() })
        let wanted = target.buildConfig.lowercased()
        guard builds.allSatisfy({ $0 == wanted || $0 == install.buildConfig?.lowercased() }) else {
            throw UpdateError.storageChanged
        }
        guard builds == [wanted] else { return true }
        // Another launcher already published the target. Preserve its current
        // language/content choices. Our own interrupted commit still needs to
        // finish the loose files and installation records.
        let storage = WoWStorageUpdate.storage(in: root)
        return FileManager.default.fileExists(atPath: WoWStorageUpdate.marker(in: root).path)
            || FileManager.default.fileExists(atPath: storage.appendingPathComponent(CASCStorageWriter.journalName).path)
    }

}

public struct UnfinishedDownload: Codable, Sendable, Equatable {
    public var formatVersion = 1
    public var request: DownloadRequest
    public var progress: UpdateProgress?
    public var keepsMacAwake: Bool
    public var failure: String?
    /// `true`: the scheduler owns this update. `false`: it was the
    /// scheduler's until the person paused or resumed it, and automatic
    /// updates wait for them to finish or cancel it. Missing in older
    /// checkpoints, whose paused downloads keep waiting for an explicit Resume.
    public var automaticUpdate: Bool?
    /// The person explicitly resumed this WoW update during play.
    public var continuesDuringGameplay: Bool?

    public init(request: DownloadRequest, progress: UpdateProgress? = nil, keepsMacAwake: Bool = false,
                failure: String? = nil, automaticUpdate: Bool = false) {
        self.request = request
        self.progress = progress
        self.keepsMacAwake = keepsMacAwake
        self.failure = failure
        self.automaticUpdate = automaticUpdate && request.kind == .update ? true : nil
    }
}
