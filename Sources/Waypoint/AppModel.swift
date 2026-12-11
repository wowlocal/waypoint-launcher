import AppKit
import Observation
import CryptoKit
import WaypointCore

/// What a look at the library reads from outside Waypoint: the installed
/// games (records and folders on disk) and the running processes. Reading
/// takes several milliseconds, and may be done off the main thread.
private struct LibraryScan: Sendable {
    var games: [Game]
    /// Those on other drives, which the main thread doesn't read.
    var otherDriveGames: [String: Game?]
    var processes: [(pid: pid_t, path: String)]

    init(_ library: GameLibrary) {
        var otherDrives = GameLibrary.OtherDrives()
        games = library.games(otherDrives: &otherDrives)
        otherDriveGames = otherDrives.read
        processes = RunningProcesses.executables()
    }
}

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case idle
        case signingIn
        case preparingWindows(UpdateProgress?)
        case launching
        case updating(UpdateProgress?)
        case pausing(UpdateProgress?)
        case paused(UpdateProgress?)
        /// Moving to the Trash, then freeing shared storage: what it's doing.
        case uninstalling(String)
        case failed(String)

        static func == (a: Phase, b: Phase) -> Bool {
            switch (a, b) {
            case (.idle, .idle), (.signingIn, .signingIn), (.launching, .launching),
                 (.updating, .updating), (.pausing, .pausing), (.paused, .paused): true
            case (.preparingWindows(let x), .preparingWindows(let y)): x == y
            case (.uninstalling(let x), .uninstalling(let y)): x == y
            case (.failed(let x), .failed(let y)): x == y
            default: false
            }
        }
    }

    private(set) var games: [Game] = []
    /// The uids of games on other drives not read yet (at launch, until the
    /// first scan off the main thread): neither listed nor offered.
    private(set) var gamesNeedingStorageRecovery = Set<String>()
    private(set) var unreadGames: Set<String> = []
    private var catalogRevision = 0
    /// Whether rows show the games' pictures and icons from Blizzard's
    /// catalog (Settings). Off: none is shown or downloaded, and those
    /// downloaded are deleted.
    var showsArtwork = UserDefaults.standard.object(forKey: "showsArtwork") as? Bool ?? true {
        didSet {
            guard showsArtwork != oldValue else { return }
            UserDefaults.standard.set(showsArtwork, forKey: "showsArtwork")
            artworkFiles = [:]
            missingArtwork = []
            if showsArtwork {
                downloadArtwork(region: regionOverride ?? Region.preferred(games: games))
            } else {
                // After a download in flight has stopped, or a file it was
                // saving would be left behind. A download started meanwhile
                // (the setting turned back on) waits for this.
                let download = artworkDownload, removal = artworkRemoval, cache = artworkCache
                download?.cancel()
                GameBanners.shared.removeAll()
                artworkRemoval = Task.detached(priority: .utility) {
                    await removal?.value
                    await download?.value
                    cache.removeAll()
                }
            }
        }
    }
    /// Goes up when pictures arrive, so the rows showing them render again.
    private var artworkRevision = 0
    @ObservationIgnored private let artworkCache = ArtworkCache()
    @ObservationIgnored private var artworkDownload: Task<Void, Never>?
    /// Deleting the pictures, after the setting was turned off.
    @ObservationIgnored private var artworkRemoval: Task<Void, Never>?
    /// Hash -> its file, for those found here since pictures last arrived:
    /// a row that has its picture doesn't ask the disk again on each render.
    @ObservationIgnored private var artworkFiles: [String: URL] = [:]
    /// Pictures that failed to download: left alone until the next launch,
    /// or until artwork is turned off and on.
    @ObservationIgnored private var missingArtwork: Set<String> = []
    /// A catalog saved by a version that didn't record pictures has none
    /// until it is read again. That is asked for once a launch, rather than
    /// waiting out the hour between readings.
    @ObservationIgnored private var askedForArtwork = false
    private var isRefreshingCatalog = false
    private var lastCatalogAttempt: Date?
    private var lastCatalogRegion: Region?
    private var discoveredGames: [Game] = []
    @ObservationIgnored private var nativeGameDirectories = Set<String>()
    @ObservationIgnored private var nativeExitObservers: [pid_t: any DispatchSourceProcess] = [:]
    private var pendingHeroesInstall: ProductInstall? {
        downloads.values.compactMap(\.request).first { $0.install.productCode == "hero" }?.install
    }
    private var heroesPlatform = UserDefaults.standard.string(forKey: "heroesPlatform").flatMap(InstallPlatform.init(rawValue:))
    private(set) var windowsEngines = WindowsEnginePreferences.load()
    private(set) var windowsCapabilities = WindowsRuntimeCapabilities(
        windowsResources: nil, bridgeResources: nil, bridgeTitles: [], graphicsResources: nil, rosettaInstalled: false
    )
    @ObservationIgnored private var windowsCapabilitiesTask: Task<Void, Never>?
    @ObservationIgnored private var windowsSessions: [String: WindowsGameSession] = [:]
    @ObservationIgnored private var windowsObservers: [Int32: any DispatchSourceProcess] = [:]
    /// Game uid -> phase, so each row shows its own progress.
    private(set) var phases: [String: Phase] = [:]
    /// Each job owns its task and retains the original install/update options.
    private let downloadQueue = DownloadQueue()
    private var downloads: [String: DownloadJob] { downloadQueue.jobs }
    private(set) var isPreparingToQuit = false
    /// Job uid -> the install folder it writes to.
    private var jobFolders: [String: String] {
        downloads.compactMapValues { $0.request.map { Self.folderKey($0.install.installPath) } }
    }
    /// Install folders a game is being uninstalled from: nothing else may
    /// touch them meanwhile (WoW versions share one).
    private var uninstallingFolders: Set<String> = []
    /// Folders whose shared storage is being cleaned after an uninstall. The
    /// other versions there can play meanwhile (the cleaner then leaves the
    /// storage alone), but nothing may write to it or be uninstalled.
    private var cleaningFolders: Set<String> = []
    private(set) var running: Set<String> = []
    /// Games (`install.uid`, as the library order, so HotS keeps its place
    /// across editions), the most recently played first: each moves to the
    /// front when it's seen starting, whatever started it. Ranks the Dock and
    /// menu bar menus; the library keeps the order the person chose.
    @ObservationIgnored private var recentlyPlayed: [String] =
        UserDefaults.standard.stringArray(forKey: AppModel.recentlyPlayedKey)
        ?? UserDefaults.standard.string(forKey: AppModel.lastPlayedKey).map { [String($0.prefix { $0 != "@" })] } ?? []
    /// Game uid -> result of the last update check.
    private(set) var updates: [String: UpdateCheck] = [:]
    @ObservationIgnored private var updateCheckSchedule = UpdateCheckSchedule()
    @ObservationIgnored var updateChecked: ((Game, UpdateCheck) -> Void)?
    /// Game uid -> the latest build the background check confirmed on disk.
    @ObservationIgnored private var confirmedUpdates: [String: String] = [:]
    private(set) var automaticUpdates = AutomaticUpdatePreferences.load()
    @ObservationIgnored private var automaticUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var forceBackgroundCheck = false
    @ObservationIgnored private var catalogCheckRequested = false
    @ObservationIgnored private var stoppingBackgroundCheck: Task<Void, Never>?
    @ObservationIgnored private var backgroundCheck: Task<Void, Never>?
    @ObservationIgnored var gameplayChanged: ((Bool) -> Void)?
    private(set) var backgroundWorkSuspended = false
    @ObservationIgnored private var needsAccountSetup = false
    @ObservationIgnored private var automaticUpdateTimer: Timer?
    @ObservationIgnored private var updateAllTask: Task<Void, Never>?
    private(set) var isUpdatingAll = false
    /// Games whose last version check failed. Their last known result stays
    /// on screen for manual updates; automatic updates wait for a fresh one.
    @ObservationIgnored private var unconfirmedUpdates: Set<String> = []
    /// Whether the automatic-update hours are open, as of the last boundary,
    /// wake or clock change: the rows' "Downloads at …" follows it.
    private(set) var automaticHoursOpen = true

    /// nil = use the region each game was installed for.
    var regionOverride: Region? {
        didSet {
            UserDefaults.standard.set(regionOverride?.rawValue, forKey: "regionOverride")
            requestBackgroundCheck(refreshCatalog: true)
        }
    }

    /// Saved Battle.net accounts, each with its own web session and last
    /// tokens, so switching between them needs no sign-in.
    private var accountList = AccountList.load() {
        didSet { accountList.save() }
    }
    var accounts: [Account] { accountList.accounts }
    /// The account games launch with.
    var activeAccount: Account? { accountList.active }
    /// The login window is open to add an account or sign one in again.
    private(set) var isAddingAccount = false
    private(set) var isManagingSavedLogin = false
    private var autoLoginStates = AutoLoginState.load() {
        didSet { AutoLoginState.save(autoLoginStates) }
    }
    @ObservationIgnored private var hearthstoneLoginCheck: Task<Void, Never>?
    @ObservationIgnored private var hearthstoneLoginRecovery = HearthstoneLoginRecovery.load() {
        didSet { if oldValue != hearthstoneLoginRecovery { hearthstoneLoginRecovery.save() } }
    }
    private var hearthstoneSignInFailure: (uid: String, pid: pid_t)?
    private var wowLoginState = WoWLoginState.load() {
        didSet { if oldValue != wowLoginState { wowLoginState.save() } }
    }
    @ObservationIgnored private var wowLogCaptures: [String: (pid: pid_t, owner: String, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var wowResultCheck: Task<Void, Never>?
    private var wowAccountStore = WoWAccountStore.load() {
        didSet { wowAccountStore.save() }
    }
    private var isFindingWoWAccounts = false
    private var profileFetches: Set<String> = []

    /// Where games are found. Its remembered locations (File ▸ Locate
    /// Installed Games) are `locatedStore`'s, as last scanned off the main
    /// thread: the main thread doesn't read their records or mount drives.
    /// Nor does it read any other drive: a game there is as the last scan
    /// off the main thread found it (`rescan`).
    @ObservationIgnored private var library: GameLibrary = {
        var library = GameLibrary()
        library.readsOtherDrives = false
        return library
    }()
    @ObservationIgnored private let locatedStore = LocatedGames.Store()
    /// Goes up when a location is remembered or forgotten: a scan of the
    /// locations begun before then is out of date.
    @ObservationIgnored private var locationsRevision = 0
    @ObservationIgnored private var rememberingEarlierInstalls: Task<Void, Never>?
    @ObservationIgnored private var remembersEarlierInstallsAgain = false
    private(set) var isLocatingGames = false

    /// File ▸ Locate Installed Games: lists games already on disk (on
    /// another drive, say) without moving or downloading anything, and
    /// remembers where they are. Asks in sheets on `window`.
    func locateInstalledGames(in window: NSWindow) async {
        guard !isLocatingGames else { return }
        isLocatingGames = true
        defer { isLocatingGames = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Locate"
        panel.message = "Choose a game’s folder, or a folder of games. Nothing is moved or downloaded."
        guard await panel.beginSheetModal(for: window) == .OK, let selection = panel.url else { return }
        var found = await Task.detached(priority: .userInitiated) { LocatedGames.locate(at: selection) }.value
        guard !found.isEmpty else {
            showAlert("No installed games found", "Choose the game’s folder (for World of Warcraft, the one with the Data folder), or a folder of games.", in: window)
            return
        }
        let imports = found.flatMap(\.installs)
        let keys = Set(imports.map(\.key))
        let folders = Set(imports.map { Self.folderKey($0.installPath) })
        guard !downloads.values.contains(where: { job in
                  guard job.state != .completed, let install = job.request?.install else { return false }
                  return keys.contains(install.key) || folders.contains(Self.folderKey(install.installPath))
              }),
              !keys.contains(where: { isBusy(uid: $0) || running.contains($0) }),
              !games.contains(where: { folders.contains(Self.folderKey($0.install.installPath)) && (isBusy($0) || running.contains($0.id)) }) else {
            showAlert("This game is in use", "Quit the game, and finish or cancel its download, then try again.", in: window)
            return
        }
        // Another copy already in the library stays the one listed.
        var kept: [Game] = []
        for index in found.indices {
            for install in found[index].installs {
                // A copy on disk; one on a drive that isn't connected gives way.
                guard let other = discoveredGames.first(where: { $0.id == install.key }),
                      Self.folderKey(other.install.installPath) != Self.folderKey(install.installPath) else { continue }
                found[index].removedKeys.append(install.key)
                kept.append(other)
            }
        }
        found.removeAll { $0.listedInstalls.isEmpty }
        let listed = Set(games.map(\.id))
        if !found.isEmpty {
            locatedStore.add(found)
            locationsChanged()
            // Games on another drive are listed once read off the main thread.
            await scansFinished()
        }
        Log.notice(.library, "located", nil, ["games": found.flatMap(\.listedInstalls).map(\.key).joined(separator: ","),
                                              "kept": kept.map(\.id).joined(separator: ",")])
        if !kept.isEmpty {
            let names = ListFormatter.localizedString(byJoining: kept.map(\.displayName))
            let copy = kept.count == 1
                ? "the copy in “\((kept[0].install.installPath as NSString).abbreviatingWithTildeInPath)”" : "the copies it has"
            showAlert("\(names) \(kept.count == 1 ? "is" : "are") already in your library", "Waypoint keeps using \(copy).", in: window)
        } else if Set(games.map(\.id)) == listed {
            // Nothing new to see (Battle.net already knew them): say it worked.
            let keys = Set(found.flatMap(\.listedInstalls).map(\.key))
            let names = discoveredGames.filter { keys.contains($0.id) }.map(\.displayName)
            showAlert(names.isEmpty ? "Your games are in your library"
                      : "\(ListFormatter.localizedString(byJoining: names)) \(names.count == 1 ? "is" : "are") in your library", nil, in: window)
        }
    }

    func canRemoveFromLibrary(_ game: Game) -> Bool {
        game.locationID != nil && downloads[game.id] == nil && !isBusy(game) && !isRunning(game)
    }

    /// Forgets a game listed from a remembered location (one whose drive
    /// isn't connected, or a folder located by mistake). Its files stay.
    func removeFromLibrary(_ game: Game) {
        guard canRemoveFromLibrary(game), let id = game.locationID else { return }
        Log.notice(.library, "removed_from_library", nil, ["uid": game.id, "offline": game.isOffline])
        locatedStore.remove(key: game.install.key, from: id)
        // Waypoint's own record of it too, so nothing (the repair of
        // Battle.net's records) writes to its folder any more. Battle.net's
        // record, if it has one, is Battle.net's; the location's list of
        // what was removed keeps it from listing the game again.
        try? library.stateStore.remove(game.install)
        updates.removeValue(forKey: game.id)
        forgetAutomaticUpdates(for: game.id)
        locationsChanged()
    }

    /// The remembered locations changed here: the library takes them as
    /// they are now. Those already scanned keep what the scan found.
    /// Without `rescanning`, the caller reloads next.
    private func locationsChanged(rescanning: Bool = true) {
        locationsRevision += 1
        library.located = LocatedGames.Scan(locations: locatedStore.locations(), disconnected: library.located.disconnected)
        if rescanning { rescan() }
    }

    private func showAlert(_ message: String, _ information: String?, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = message
        if let information { alert.informativeText = information }
        alert.beginSheetModal(for: window)
    }

    private let loginWindow = LoginWindow()
    /// Per bundle id, like the web sessions, so test builds never share
    /// keychain items with the installed app.
    private let tokenVault = TokenVault(service: "\(Bundle.main.bundleIdentifier ?? "Waypoint"): Battle.net login tokens")
    private let credentialVault = CredentialVault(service: "\(Bundle.main.bundleIdentifier ?? "Waypoint"): Battle.net passwords")
    private var observers: [NSObjectProtocol] = []
    /// The repair of Battle.net's records that is running, off the main thread.
    @ObservationIgnored private var metadataRepair: Task<Void, Never>?
    /// Another repair was asked for meanwhile; it runs when this one ends.
    @ObservationIgnored private var repairsMetadataAgain = false
    /// Waits for Battle.net to quit, then repairs.
    @ObservationIgnored private var metadataRepairRetry: BattleNet.ExitWait?
    /// How many times the games (`show`) and which of them run
    /// (`refreshRunning`) have been set. What a scan read off the main thread
    /// isn't shown if the same was set meanwhile: that came from a read on
    /// the main thread, and there's no telling which of the two is later.
    @ObservationIgnored private var scansShown = 0
    @ObservationIgnored private var runningShown = 0
    @ObservationIgnored private var scanOffMainThread: Task<Void, Never>?
    /// Waypoint was returned to again while a scan was being read; another
    /// follows it.
    @ObservationIgnored private var scansAgain = false

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        Log.notice(.app, "started", nil, [
            "version": info["CFBundleShortVersionString"] as? String ?? "dev",
            "build": info["CFBundleVersion"] as? String ?? "dev",
            "path": Bundle.main.bundlePath,
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
        ])
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Log.notice(.app, "quitting")
            Diagnostics.shared.flush()
        })
        regionOverride = UserDefaults.standard.string(forKey: "regionOverride").flatMap(Region.init(rawValue:))
        // Artwork is off: nothing of it should be left, even if the last
        // run ended before it could delete it.
        if !showsArtwork {
            let cache = artworkCache
            Task.detached(priority: .utility) { cache.removeAll() }
        }
        // Reads the logs only while that one-time import is still to do.
        downloadQueue.recoverLegacyInstalls(events: Diagnostics.shared.events())
        // Until they're scanned (when Waypoint becomes active): which drives
        // are there, from the list of mounted volumes alone.
        library.located = .unscanned(locatedStore.locations())
        refreshWindowsCapabilities()
        reload()
        rememberEarlierInstallLocations()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                MainActor.assumeIsolated {
                    self?.workspaceApplicationChanged(pid: pid, launched: name == NSWorkspace.didLaunchApplicationNotification)
                }
            })
        }
        for name in [Notification.Name.NSSystemTimeZoneDidChange, NSNotification.Name.NSSystemClockDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleAutomaticUpdates() }
            })
        }
        // A drive connected or ejected: its remembered games come online or
        // go offline.
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A real eject or mount changes which folders can be used, even during play.
                    self.scanOffMainThreadOnce()
                    if name == NSWorkspace.didMountNotification { self.rememberEarlierInstallLocations() }
                }
            })
        }
        // Coming back to Waypoint picks up games installed or removed
        // meanwhile, and checks for updates (throttled).
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshLibraryInBackground()
            }
        })
        requestBackgroundCheck(refreshCatalog: true)
        Task {
            await WebSession.deleteAll(except: Set(accounts.map(\.session)))
            needsAccountSetup = true
            startAccountSetupIfNeeded()
        }
    }

    private func workspaceApplicationChanged(pid: pid_t?, launched: Bool) {
        if backgroundWorkSuspended, !nativeGameDirectories.isEmpty {
            // Game exits have their own process sources. For launches, the kernel
            // identifies the executable without reading every app bundle from disk.
            if !launched { return }
            if let pid, let path = RunningProcesses.executablePath(of: pid),
               !nativeGameDirectories.contains(URL(fileURLWithPath: path).deletingLastPathComponent().path) { return }
        }
        refreshRunning()
        if !backgroundWorkSuspended { Task { await pauseAutomaticUpdatesForBattleNet() } }
    }

    private func startAccountSetupIfNeeded() {
        Task {
            guard needsAccountSetup, !backgroundWorkSuspended else { return }
            needsAccountSetup = false
            await setUpAccounts()
        }
    }

    private func refreshLibraryInBackground() {
        guard !backgroundWorkSuspended, !isPreparingToQuit else { return }
        reloadOffMainThread()
        rememberEarlierInstallLocations()
        requestBackgroundCheck(refreshCatalog: true)
    }

    func requestBackgroundCheck(refreshCatalog: Bool = false, force: Bool = false) {
        guard !backgroundWorkSuspended, !isPreparingToQuit else { return }
        if refreshCatalog { catalogCheckRequested = true }
        if force { forceBackgroundCheck = true }
        guard backgroundCheck == nil else { return }
        let previous = stoppingBackgroundCheck
        backgroundCheck = Task {
            await previous?.value
            if !Task.isCancelled { stoppingBackgroundCheck = nil }
            defer { if !Task.isCancelled { backgroundCheck = nil } }
            while let scan = scanOffMainThread { await scan.value }
            guard !Task.isCancelled else { return }
            repeat {
                if catalogCheckRequested {
                    catalogCheckRequested = false
                    await self.refreshCatalog()
                }
                guard !Task.isCancelled else { return }
                let force = forceBackgroundCheck
                forceBackgroundCheck = false
                await checkForUpdatesInBackground(force: force)
            } while (catalogCheckRequested || forceBackgroundCheck) && !Task.isCancelled
        }
    }

    /// Fills in Battle.net's records of the games Waypoint installed, off
    /// the main thread: a repair looks through every process several times,
    /// and with World of Warcraft installed walks the game's Data folder.
    /// Run inline, that held up every return to Waypoint. One repair runs at
    /// a time; a request made meanwhile runs when it ends.
    private func repairInstallMetadata() {
        guard metadataRepairRetry == nil, !backgroundWorkSuspended else { return }
        guard metadataRepair == nil else {
            repairsMetadataAgain = true
            return
        }
        let store = library.stateStore, database = library.agentDatabase
        // Detached, and not awaited from here: awaiting would lend it the
        // main thread's priority, and it would compete with the launch.
        metadataRepair = Task.detached(priority: .utility) { [weak self] in
            // nil: Battle.net is running. Otherwise, how much was repaired.
            var repaired: Int? = 0
            if !BattleNet.running().isEmpty {
                repaired = nil
            } else {
                do {
                    repaired = try BattleNetInstallMetadata.repair(store: store, agentDatabase: database, checkCancellation: Task.checkCancellation)
                } catch is CancellationError {
                    // The last game exiting schedules the next repair.
                } catch UpdateError.battleNetRunning {
                    repaired = nil // It started meanwhile.
                } catch {
                    Log.warning(.install, "battlenet_metadata_repair_failed", nil, ["error": error])
                }
            }
            await self?.metadataRepairEnded(repaired)
        }
    }

    private func metadataRepairEnded(_ repaired: Int?) {
        metadataRepair = nil
        guard !backgroundWorkSuspended else { repairsMetadataAgain = false; return }
        if repaired == nil {
            repairsMetadataAgain = false
            repairWhenBattleNetQuits()
        } else if repairsMetadataAgain {
            repairsMetadataAgain = false
            repairInstallMetadata()
        }
        // The scan reads the records a repair adds.
        if let repaired, repaired > 0 { rescan() }
    }

    /// An app update can restart Waypoint while Battle.net is open. Wait for
    /// its background Agent too; never race its database writer.
    private func repairWhenBattleNetQuits() {
        guard metadataRepairRetry == nil else { return }
        metadataRepairRetry = BattleNet.ExitWait { [weak self] in
            guard let self else { return }
            self.metadataRepairRetry = nil
            self.reload()
        }
    }

    func reload() {
        rescan()
        repairInstallMetadata()
    }

    /// `reload` for coming back to Waypoint, which happens far more often
    /// than anything changes: the disk and the process list are read off the
    /// main thread, so the window comes forward without waiting for them.
    private func reloadOffMainThread() {
        repairInstallMetadata()
        scanOffMainThreadOnce()
    }

    private func scanOffMainThreadOnce() {
        guard scanOffMainThread == nil else {
            scansAgain = true
            return
        }
        let library = library, scans = scansShown, running = runningShown, revision = locationsRevision
        scanOffMainThread = Task.detached(priority: .userInitiated) { [weak self] in
            var library = library
            // The remembered locations, and other drives, are read here
            // only, never on the main thread.
            library.readsOtherDrives = true
            library.located = LocatedGames.scan(library.located.locations)
            let scan = LibraryScan(library)
            let capabilities = WindowsRuntimeCapabilities.detect()
            await self?.scannedOffMainThread(scan, located: library.located, capabilities: capabilities,
                                             revision: revision, afterScans: scans, running: running)
        }
    }

    /// Returns once the scans off the main thread asked for so far are shown.
    private func scansFinished() async {
        while let scan = scanOffMainThread { await scan.value }
    }

    private func scannedOffMainThread(_ scan: LibraryScan, located: LocatedGames.Scan,
                                      capabilities: WindowsRuntimeCapabilities, revision: Int,
                                      afterScans scans: Int, running: Int) {
        scanOffMainThread = nil
        let capabilitiesChanged = capabilities != windowsCapabilities
        if capabilitiesChanged { windowsCapabilities = capabilities }
        let locatedChanged = revision == locationsRevision && located != library.located
        // A location was remembered or forgotten meanwhile: what this scan
        // found out about the others (a drive ejected) is read again.
        if revision != locationsRevision { scansAgain = true }
        if locatedChanged {
            library.located = located
            // Where a renamed drive's folder is now, and the games there.
            locatedStore.update(with: located.locations)
        }
        if scans == scansShown {
            // What the main thread knows of other drives from now on. A scan
            // that isn't shown may predate an install or uninstall since;
            // one that skipped other drives asked for another meanwhile.
            library.otherDriveGames = scan.otherDriveGames
            unreadGames = []
            show(scan.games, processes: running == runningShown ? scan.processes : nil)
        } else if locatedChanged {
            // What was shown meanwhile went by the locations as they were.
            rescan()
        } else if capabilitiesChanged {
            reselectHeroesEdition()
        }
        if scansAgain {
            scansAgain = false
            if !backgroundWorkSuspended { scanOffMainThreadOnce() }
        }
    }

    /// Reads which games are installed and running, and shows that. Cheap
    /// next to the repair of Battle.net's records, which runs beside it (see
    /// `repairInstallMetadata`). Games on other drives are as last read
    /// there, and are read again off the main thread.
    private func rescan() {
        var otherDrives = GameLibrary.OtherDrives()
        let found = library.games(otherDrives: &otherDrives)
        unreadGames = otherDrives.unread
        show(found, processes: nil)
        if otherDrives.skipped, !backgroundWorkSuspended { scanOffMainThreadOnce() }
    }

    /// `found`: the games on record, installed or not. `processes`: the
    /// process list read with them, or nil to read it now.
    private func show(_ found: [Game], processes: [(pid: pid_t, path: String)]?) {
        scansShown += 1
        downloadQueue.restoreAvailableJobs()
        // Battle.net's records outlive a game whose files are gone (moved to
        // the Trash, or uninstalled here): only what's on disk is listed.
        discoveredGames = found.filter(\.isInstalled)
        // Except those on a remembered drive that isn't connected: they stay,
        // and aren't offered for download again.
        var all = found.filter(\.isListed)
        if let pendingHeroesInstall {
            all.removeAll { $0.id == pendingHeroesInstall.key }
            all.append(library.game(for: pendingHeroesInstall))
        }
        // A game being uninstalled keeps its row until that's done.
        for game in games where !all.contains(where: { $0.id == game.id }) {
            if case .uninstalling = phases[game.id] { all.append(game) }
        }
        let heroes = all.filter { $0.install.uid == "heroes" }
        let preferred: InstallPlatform = if windowsCapabilities.isAnyEngineAvailable(for: .heroes) {
            heroesPlatform ?? (recommendsWindowsHeroes ? .windows : .macOS)
        } else {
            .macOS
        }
        let selected = heroes.first { $0.id == pendingHeroesInstall?.key }
            ?? heroes.first { $0.install.platform == preferred } ?? heroes.first
        var addedHeroes = false
        games = LibraryOrder.sorted(all.filter { game in
            guard game.install.uid == "heroes" else { return true }
            guard !addedHeroes, game.id == selected?.id else { return false }
            addedHeroes = true
            return true
        }, by: libraryOrder, id: \.install.uid)
        refreshRunning(processes: processes)
        for (uid, job) in downloads where job.pendingGameplayRestore {
            guard let request = job.request, let game = discoveredGames.first(where: { $0.id == uid }),
                  game.install.productCode == request.install.productCode, Self.folderKey(game.install.installPath) == Self.folderKey(request.install.installPath), !game.isOffline else { continue }
            Task {
                guard !isPreparingToQuit, downloads[uid] === job, job.pendingGameplayRestore, job.canResume else { return }
                if request.install != game.install, request.install.buildConfig == game.install.buildConfig {
                    var refreshed = request
                    refreshed.install = game.install
                    guard job.enableGameplayContinuation(updating: refreshed) else { return }
                }
                await runDownload(uid: uid)
            }
        }
        Log.info(.library, "scanned", nil, ["games": games.map { "\($0.install.uid)@\($0.install.version ?? "?")" }.joined(separator: ","),
                                            "missing": found.filter { !$0.isInstalled && !$0.isOffline }.map(\.id).joined(separator: ","),
                                            "offline": found.filter(\.isOffline).map(\.id).joined(separator: ",")])
    }

    /// The order the library's games were dragged into, by uid.
    private var libraryOrder = UserDefaults.standard.stringArray(forKey: "libraryOrder") ?? [] {
        didSet { UserDefaults.standard.set(libraryOrder, forKey: "libraryOrder") }
    }

    /// Drops the game with uid `uid` before the one with `target`, or last
    /// with nil, and remembers the order.
    func moveGame(_ uid: String, before target: String?) {
        libraryOrder = LibraryOrder.moving(uid, before: target, in: games.map(\.install.uid), remembered: libraryOrder)
        games = LibraryOrder.sorted(games, by: libraryOrder, id: \.install.uid)
        Log.info(.library, "reordered", nil, ["uid": uid])
        scheduleAutomaticUpdates()
    }

    func heroesEdition(_ platform: InstallPlatform) -> Game? {
        discoveredGames.first { $0.install.uid == "heroes" && $0.install.platform == platform }
    }

    func selectHeroesEdition(_ platform: InstallPlatform) {
        heroesPlatform = platform
        UserDefaults.standard.set(platform.rawValue, forKey: "heroesPlatform")
        reload()
    }

    private func refreshWindowsCapabilities() {
        windowsCapabilitiesTask?.cancel()
        windowsCapabilitiesTask = Task.detached(priority: .userInitiated) { [weak self] in
            let capabilities = WindowsRuntimeCapabilities.detect()
            await self?.applyWindowsCapabilities(capabilities)
        }
    }

    private func applyWindowsCapabilities(_ capabilities: WindowsRuntimeCapabilities) {
        guard capabilities != windowsCapabilities else { return }
        windowsCapabilities = capabilities
        reselectHeroesEdition()
    }

    /// Re-evaluates which installed HotS edition is shown from the already
    /// discovered games without re-scanning disk or advancing `scansShown`.
    private func reselectHeroesEdition() {
        let heroes = discoveredGames.filter { $0.install.uid == "heroes" }
        guard heroes.count > 1 || (heroes.count == 1 && !games.contains(where: { $0.id == heroes[0].id })) else { return }
        let preferred: InstallPlatform = if windowsCapabilities.isAnyEngineAvailable(for: .heroes) {
            heroesPlatform ?? (recommendsWindowsHeroes ? .windows : .macOS)
        } else {
            .macOS
        }
        guard let selected = heroes.first(where: { $0.id == pendingHeroesInstall?.key })
            ?? heroes.first(where: { $0.install.platform == preferred })
            ?? heroes.first else { return }
        guard !games.contains(where: { $0.id == selected.id }) else { return }
        var updated = games.filter { $0.install.uid != "heroes" }
        updated.append(selected)
        games = LibraryOrder.sorted(updated, by: libraryOrder, id: \.install.uid)
    }

    func windowsEngine(for title: WindowsTitle) -> WindowsEngine? {
        windowsCapabilities.effectiveEngine(for: title, preferences: windowsEngines)
    }

    func windowsEngine(for game: Game) -> WindowsEngine? {
        WindowsTitle.forInstall(game.install).flatMap { windowsEngine(for: $0) }
    }

    func explicitWindowsEngine(for title: WindowsTitle) -> WindowsEngine? {
        windowsEngines.explicitOverride(for: title)
    }

    func stickyWindowsEngine(for title: WindowsTitle) -> WindowsEngine? {
        windowsEngines.stickyEngine(for: title)
    }

    func offersWindowsEngineChoice(for title: WindowsTitle) -> Bool {
        windowsCapabilities.offersChoice(for: title)
    }

    /// Recommend the Windows edition of HotS by default only when the qualified
    /// Wine runtime is available; Mach9 remains an explicit opt-in choice.
    var recommendsWindowsHeroes: Bool {
        windowsCapabilities.isAvailable(.heroes, for: .wine)
    }

    var offersWindowsHeroesInstall: Bool {
        windowsCapabilities.isAnyEngineAvailable(for: .heroes)
    }

    private func recordWindowsLaunch(_ engine: WindowsEngine, for title: WindowsTitle) {
        var preferences = windowsEngines
        preferences.recordLaunch(engine, for: title)
        guard preferences != windowsEngines else { return }
        windowsEngines = preferences
        windowsEngines.save()
    }

    /// Changes a title's runtime override (`nil` follows the global default).
    /// When the new choice requires Apple's graphics license, presents the
    /// license sheet before committing, merges only this title onto the latest
    /// preferences afterwards, and keeps the previous choice on cancel.
    @discardableResult
    func setWindowsEngine(_ choice: WindowsEngine?, for title: WindowsTitle, over window: NSWindow? = nil) async -> Bool {
        if let choice, !windowsCapabilities.isAvailable(title, for: choice) { return false }
        var preview = windowsEngines
        preview.set(choice, for: title)
        guard let previewResolved = windowsCapabilities.effectiveEngine(for: title, preferences: preview) else { return false }
        let previous = windowsEngine(for: title)
        if previewResolved != previous || choice != explicitWindowsEngine(for: title) || stickyWindowsEngine(for: title) != nil {
            if title.usesAppleGraphics(for: previewResolved) {
                guard await acceptGraphicsLicense(for: title, engine: previewResolved, over: window) else { return false }
            }
        }
        // Re-read current preferences after awaiting the sheet so concurrent
        // Settings edits to `defaultEngine` or other titles are preserved.
        var merged = windowsEngines
        merged.set(choice, for: title)
        guard let resolved = windowsCapabilities.effectiveEngine(for: title, preferences: merged) else { return false }
        if title.usesAppleGraphics(for: resolved), !hasAcceptedGraphicsLicense(for: title, engine: resolved) {
            guard await acceptGraphicsLicense(for: title, engine: resolved, over: window) else { return false }
            merged = windowsEngines
            merged.set(choice, for: title)
            guard let finalResolved = windowsCapabilities.effectiveEngine(for: title, preferences: merged),
                  !title.usesAppleGraphics(for: finalResolved) || hasAcceptedGraphicsLicense(for: title, engine: finalResolved) else {
                return false
            }
        }
        guard merged != windowsEngines else { return true }
        windowsEngines = merged
        windowsEngines.save()
        Log.notice(.app, "windows_engine_changed", nil, ["title": title.rawValue, "choice": choice?.rawValue ?? "default", "engine": resolved.rawValue])
        return true
    }

    var usesMach9ByDefault: Bool {
        windowsEngines.defaultEngine == .mach9
    }

    /// Updates the global default Windows runtime, preserving explicit per-game
    /// selections. Switching back to Wine collects Apple's graphics license
    /// upfront when an installed or installing game following the default needs it.
    @discardableResult
    func setUsesMach9ByDefault(_ enabled: Bool, over window: NSWindow? = nil) async -> Bool {
        let nextDefault: WindowsEngine = enabled ? .mach9 : .wine
        guard windowsEngines.defaultEngine != nextDefault else { return true }
        if nextDefault == .wine {
            let installedTitles = games.compactMap { WindowsTitle.forInstall($0.install) }
            let pendingTitles = downloads.values.compactMap(\.request)
                .filter { $0.kind == .install }
                .compactMap { WindowsTitle.forInstall($0.install) }
            let needsConsent = (installedTitles + pendingTitles).first { title in
                windowsEngines.explicitOverride(for: title) == nil
                    && windowsEngines.stickyEngine(for: title) == nil
                    && windowsCapabilities.isAvailable(title, for: .wine)
                    && title.usesAppleGraphics(for: .wine)
                    && !hasAcceptedGraphicsLicense(for: title, engine: .wine)
            }
            if let needsConsent {
                guard await acceptGraphicsLicense(for: needsConsent, engine: .wine, over: window) else { return false }
            }
        }
        var preferences = windowsEngines
        preferences.setDefault(nextDefault)
        guard preferences != windowsEngines else { return true }
        windowsEngines = preferences
        windowsEngines.save()
        Log.notice(.app, "windows_engine_default_changed", nil, ["engine": nextDefault.rawValue])
        return true
    }

    /// Shown in Settings only when this Mac can choose between both runtimes.
    var offersMach9Setting: Bool {
        windowsCapabilities.offersAnyChoice
    }

    func defaultPlatform(for product: InstallableProduct) -> InstallPlatform {
        if let pending = downloads.values.compactMap(\.request).first(where: { $0.install.uid == product.uid }) {
            return pending.install.platform
        }
        if product.productCode == "hero" {
            return pendingHeroesInstall?.platform ?? (recommendsWindowsHeroes ? .windows : .macOS)
        }
        if product.supportedPlatforms == [.windows] { return .windows }
        return .macOS
    }

    /// The platform a not-yet-installed game's row names: its download's, or
    /// the only one it has. nil for HotS without a download: the install sheet
    /// picks its edition, so the row doesn't promise one.
    func shownPlatform(for product: InstallableProduct) -> InstallPlatform? {
        downloads.values.compactMap(\.request).first { $0.install.uid == product.uid }?.install.platform
            ?? product.onlyPlatform
    }

    func isRunning(_ game: Game) -> Bool {
        game.install.uid == "heroes" ? (running.contains("heroes") || running.contains("heroes@windows")) : running.contains(game.id)
    }

    // MARK: Updates

    func automaticallyUpdates(_ game: Game) -> Bool { automaticUpdates.enabledGames.contains(game.id) }

    /// Opted in, and this build wasn't canceled or failed: Waypoint will
    /// download it by itself, now or in the next allowed hours.
    private func willUpdateAutomatically(_ game: Game, to build: String) -> Bool {
        automaticallyUpdates(game) && automaticUpdates.skippedBuilds[game.id] != build
    }

    /// For the library row. A paused download the scheduler will pick up
    /// again says so instead of a plain "Paused"; a waiting update says when
    /// it downloads. Nil when there's nothing automatic to tell.
    func automaticUpdateStatus(for game: Game) -> String? {
        // Another download the person paused holds everything: no promise.
        guard !automaticUpdatesHeld else { return nil }
        if let job = downloads[game.id] {
            guard job.isAutomaticUpdate, job.state == .paused else { return nil }
            if !automaticHoursOpen { return "Resumes at \(automaticStartTime)" }
            return "Resumes automatically"
        }
        guard let check = availableUpdate(for: game), willUpdateAutomatically(game, to: check.latest.buildConfig) else { return nil }
        if !automaticHoursOpen { return "Downloads at \(automaticStartTime)" }
        return isPlaying ? "Downloads when you stop playing" : nil
    }

    /// A game in the library is running: automatic updates wait until none
    /// is, so a download doesn't slow the game down. The person can still
    /// finish one now (`updateNow`). A launch that stalled ("Needs
    /// attention") isn't play, and doesn't hold every other game's updates.
    private var isPlaying: Bool {
        running.contains { uid in
            if let game = discoveredGames.first(where: { $0.id == uid }), game.install.platform == .windows,
               WindowsTitle.forInstall(game.install) != .heroes {
                // A Wine helper can exist before the launch succeeds, or after it stalls.
                switch phases[uid] {
                case .preparingWindows, .signingIn, .launching, .failed: return false
                default: break
                }
            }
            return true
        }
    }

    /// An automatic update paused for its schedule or Battle.net offers Update Now.
    func isWaitingForSchedule(uid: String) -> Bool {
        downloads[uid].map { $0.isAutomaticUpdate && $0.state == .paused } ?? false
    }

    /// Update Now on an update the schedule paused: a Resume, which makes
    /// the download the person's. Like the scheduler, it first makes sure
    /// the checkpoint is not stale: if another launcher changed the game on
    /// disk, or Blizzard has a newer build than it targets, the update starts
    /// afresh (an ordinary one, as Update starts) rather than finishing an
    /// older build over a newer one. Verified data is reused either way.
    /// Without a version check yet (just launched, offline), it resumes.
    func updateNow(uid: String) async {
        guard isWaitingForSchedule(uid: uid) else { return }
        await resumeDownload(uid: uid)
    }

    /// "2:00 AM" or "02:00", as the Mac's settings show times. The hours are
    /// wall-clock times, so they're formatted in a fixed zone.
    private var automaticStartTime: String {
        let minute = automaticUpdates.startMinute
        let date = Self.wallClock.calendar.date(from: DateComponents(year: 2001, month: 1, day: 15,
                                                                    hour: minute / 60, minute: minute % 60))
        return date.map(Self.wallClock.string(from:)) ?? ""
    }

    private static let wallClock: DateFormatter = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    func setAutomaticallyUpdates(_ enabled: Bool, for game: Game) {
        var preferences = automaticUpdates
        if enabled {
            preferences.enabledGames.insert(game.id)
            preferences.skippedBuilds.removeValue(forKey: game.id)
        } else {
            preferences.enabledGames.remove(game.id)
        }
        setAutomaticUpdates(preferences)
    }

    func setAutomaticUpdates(_ preferences: AutomaticUpdatePreferences) {
        guard preferences != automaticUpdates else { return }
        automaticUpdates = preferences
        automaticUpdates.save()
        // Turning a game off governs future updates: a download already
        // under way finishes as an ordinary one, and no longer holds others.
        for (uid, job) in downloads where (job.isAutomaticUpdate || job.isTakenOverFromSchedule)
            && !preferences.enabledGames.contains(uid) {
            takeManualControl(of: uid, byPerson: false)
        }
        // The scheduler checks the live build itself before it starts
        // anything, so a settings change needs no network request of its own.
        scheduleAutomaticUpdates()
    }

    /// An uninstalled or removed game takes its automatic-update choice with
    /// it: installed again, it starts off like any new game.
    private func forgetAutomaticUpdates(for uid: String) {
        guard automaticUpdates.enabledGames.contains(uid) || automaticUpdates.skippedBuilds[uid] != nil else { return }
        automaticUpdates.enabledGames.remove(uid)
        automaticUpdates.skippedBuilds.removeValue(forKey: uid)
        automaticUpdates.save()
    }

    /// The person paused or resumed an automatic update: no other one starts
    /// until it finishes or they cancel it, just as Update All Games stops.
    private var automaticUpdatesHeld: Bool { downloads.values.contains { $0.isTakenOverFromSchedule } }

    /// Pause once per play session. A deliberate Resume during play must survive
    /// subsequent workspace notifications, including a second game starting.
    private func updateGameplaySuspension() {
        let playing = isPlaying
        guard playing != backgroundWorkSuspended else { return }
        backgroundWorkSuspended = playing
        Log.info(.app, playing ? "background_work_suspended" : "background_work_resumed")
        if playing {
            updateAllTask?.cancel()
            downloadQueue.pauseForGameplay()
            if let backgroundCheck {
                backgroundCheck.cancel()
                stoppingBackgroundCheck = backgroundCheck
                self.backgroundCheck = nil
            }
            automaticUpdateTask?.cancel()
            metadataRepair?.cancel()
            metadataRepairRetry?.cancel()
            metadataRepairRetry = nil
            artworkDownload?.cancel()
        } else {
            Task {
                guard !backgroundWorkSuspended, !isPreparingToQuit else { return }
                refreshLibraryInBackground()
                startAccountSetupIfNeeded()
                downloadArtwork(region: regionOverride ?? Region.preferred(games: games))
            }
        }
        gameplayChanged?(playing)
    }

    /// Re-arm for wall-clock boundaries rather than waiting for the normal
    /// thirty-minute update poll. Only scheduler-owned jobs may be resumed.
    func scheduleAutomaticUpdates() {
        automaticUpdateTimer?.invalidate()
        automaticUpdateTimer = nil
        guard !isPreparingToQuit else { return }
        updateGameplaySuspension()
        guard !backgroundWorkSuspended else { return }
        let hoursOpen = automaticUpdates.allowsDownloads()
        if automaticHoursOpen != hoursOpen { automaticHoursOpen = hoursOpen }
        if let boundary = automaticUpdates.nextBoundary() {
            let timer = Timer(fire: boundary, interval: 0, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    self?.scheduleAutomaticUpdates()
                    self?.requestBackgroundCheck()
                }
            }
            automaticUpdateTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        forgetObsoleteAutomaticCheckpoints()
        for (uid, job) in downloads where job.isAutomaticUpdate {
            let build = job.request?.target?.buildConfig ?? ""
            let game = games.first { $0.id == uid }
            if !automaticUpdates.allowsUpdate(gameID: uid, build: build)
                || game.map({ !automaticFolderIsAvailable(for: $0) }) ?? true { job.pause() }
        }
        guard automaticUpdateTask == nil, !isUpdatingAll, !hasActiveDownloads, !automaticUpdatesHeld, !isPlaying,
              !automaticUpdates.enabledGames.isEmpty, automaticUpdates.allowsDownloads() else { return }
        automaticUpdateTask = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticUpdateTask = nil }
            await self.runAutomaticUpdates()
        }
    }

    private func runAutomaticUpdates() async {
        // This runs whenever the running apps change, so everything cheap
        // comes first: the drives are read and Blizzard asked only when the
        // last known results say an update could start now.
        guard nextAutomaticUpdate() != nil, await Self.battleNetIsClosed(), !Task.isCancelled, !isPlaying else { return }
        // A new live build alone is not enough: another launcher may have
        // installed it since our last scan. Re-read before planning any write.
        scanOffMainThreadOnce()
        await scansFinished()
        guard await checkForUpdates(force: true, announces: false) else { return }
        while !Task.isCancelled, !isPlaying, !isPreparingToQuit, !isUpdatingAll, automaticUpdates.allowsDownloads(), !hasActiveDownloads {
            guard await Self.battleNetIsClosed() else { return }
            // Library order is also download priority, with no second list
            // of priorities to maintain. New automatic work waits for manual downloads.
            guard let selected = nextAutomaticUpdate(), let game = games.first(where: { $0.id == selected.id }) else { return }
            let volume = await Self.volumeUUID(game.install.installPath)
            guard !Task.isCancelled, !isPreparingToQuit, !isUpdatingAll, !hasActiveDownloads,
                  let current = games.first(where: { $0.id == game.id }),
                  current.install == game.install, let check = availableUpdate(for: current),
                  automaticUpdates.allowsUpdate(gameID: current.id, build: check.latest.buildConfig),
                  automaticFolderIsAvailable(for: current) else { return }
            // Settings, priority, processes or downloads can change during
            // the volume lookup. Select again before committing to this job.
            guard nextAutomaticUpdate() == selected else { continue }
            if let job = downloads[current.id] {
                guard job.isAutomaticUpdate, job.state == .paused, canResumeDownload(uid: current.id) else { return }
                // An interrupted download must never restore an older build
                // after Blizzard or another launcher has moved the game on.
                if job.request?.target?.buildConfig != check.latest.buildConfig || job.request?.install != current.install {
                    do { try downloadQueue.remove(key: current.id) }
                    catch { Log.warning(.cdn, "automatic_replan_failed", nil, ["uid": current.id, "error": error]); return }
                } else {
                    await runDownload(uid: current.id)
                    continue
                }
            }
            guard canUpdate(current), automaticFolderIsAvailable(for: current) else { return }
            Log.info(.gameUpdate, "automatic_update_requested", nil, ["uid": current.id])
            await startDownload(DownloadRequest(kind: .update, install: current.install,
                product: InstallableProduct.forProduct(current.install.productCode), target: check.latest),
                volumeUUID: volume, automaticUpdate: true)
        }
    }

    private static func battleNetIsClosed() async -> Bool {
        await Task.detached(priority: .utility) { BattleNet.running().isEmpty }.value
    }

    /// Another launcher may have finished a paused automatic update: its
    /// checkpoint targets the build now installed. Forget only the
    /// checkpoint; downloaded data is left untouched. One the person paused
    /// goes too, or it would hold the other games' updates for nothing.
    private func forgetObsoleteAutomaticCheckpoints() {
        for game in games where game.isInstalled {
            guard let job = downloads[game.id], !job.continuesDuringGameplay, job.isAutomaticUpdate || job.isTakenOverFromSchedule, job.state == .paused,
                  let target = job.request?.target?.buildConfig, target == game.install.buildConfig else { continue }
            do { try downloadQueue.remove(key: game.id) }
            catch { Log.warning(.cdn, "automatic_checkpoint_cleanup_failed", nil, ["uid": game.id, "error": error]) }
        }
    }

    private func nextAutomaticUpdate() -> AutomaticUpdateCandidate? {
        guard !automaticUpdatesHeld else { return nil }
        let candidates = games.compactMap { game -> AutomaticUpdateCandidate? in
            guard !unconfirmedUpdates.contains(game.id), let check = availableUpdate(for: game) else { return nil }
            let folderAvailable = automaticFolderIsAvailable(for: game)
            let job = downloads[game.id]
            return AutomaticUpdateCandidate(id: game.id, build: check.latest.buildConfig,
                canStart: canUpdate(game) && folderAvailable,
                canResume: job?.isAutomaticUpdate == true && job?.state == .paused
                    && canResumeDownload(uid: game.id) && folderAvailable)
        }
        return AutomaticUpdateSelection.next(in: candidates, preferences: automaticUpdates,
            hasActiveDownloads: hasActiveDownloads, isUpdatingAll: isUpdatingAll, isQuitting: isPreparingToQuit,
            isPlaying: isPlaying)
    }

    private func pauseAutomaticUpdatesForBattleNet() async {
        guard downloads.values.contains(where: { $0.isAutomaticUpdate && $0.canPause }) else { return }
        guard await Task.detached(priority: .utility, operation: { !BattleNet.running().isEmpty }).value else { return }
        for job in downloads.values where job.isAutomaticUpdate { job.pause() }
    }

    private func automaticFolderIsAvailable(for game: Game) -> Bool {
        let folder = Self.folderKey(game.install.installPath)
        // A paused sibling owns shared CASC storage too. Do not update a
        // different WoW edition until that job is finished or cancelled.
        return game.isInstalled && !isRunning(game) && !isPreparingToQuit
            && !uninstallingFolders.contains(folder) && !cleaningFolders.contains(folder)
            && !discoveredGames.contains { $0.id != game.id && Self.folderKey($0.install.installPath) == folder && (isRunning($0) || isBusy($0)) }
            && !jobFolders.contains { $0.key != game.id && $0.value == folder }
    }

    var canUpdateAllGames: Bool {
        !isPreparingToQuit && !isUpdatingAll && games.contains { availableUpdate(for: $0) != nil && canUpdate($0) }
    }

    func updateAllGames() async {
        guard canUpdateAllGames else { return }
        isUpdatingAll = true
        let task = Task { await runUpdateAllGames() }
        updateAllTask = task
        await task.value
        updateAllTask = nil
        isUpdatingAll = false
        scheduleAutomaticUpdates()
    }

    private func runUpdateAllGames() async {
        // Let an already-running automatic update finish; no second batch
        // starts alongside it. Paused or failed jobs still need manual Resume.
        await automaticUpdateTask?.value
        guard !Task.isCancelled else { return }
        scanOffMainThreadOnce()
        await scansFinished()
        guard !Task.isCancelled else { return }
        await checkForUpdates(force: true)
        for uid in games.map(\.id) {
            guard !Task.isCancelled, !isPreparingToQuit else { return }
            guard let game = games.first(where: { $0.id == uid }), availableUpdate(for: game) != nil,
                  canUpdate(game), automaticFolderIsAvailable(for: game) else { continue }
            await update(game)
            // A pause or a failure stops the batch, rather than silently
            // beginning another large download after the person stopped one.
            if downloads[uid] != nil { return }
        }
    }

    /// A user Pause or Resume takes precedence over scheduling, including
    /// after restarting: the scheduler no longer pauses or resumes this job.
    private func takeManualControl(of uid: String, byPerson: Bool = true) {
        do { try downloads[uid]?.makeManual(byPerson: byPerson) }
        catch { Log.warning(.cdn, "automatic_control_save_failed", nil, ["uid": uid, "error": error]) }
    }

    /// Canceling an automatic update means "not this build": the scheduler
    /// must not download it again right away. Only an explicit cancel of the
    /// scheduler's own download says that; a manual one, Play, uninstalling
    /// and pausing don't.
    private func skipAutomaticUpdate(of uid: String) {
        guard isAutomaticDownload(uid: uid), automaticUpdates.enabledGames.contains(uid),
              let build = downloads[uid]?.request?.target?.buildConfig else { return }
        automaticUpdates.skippedBuilds[uid] = build
        automaticUpdates.save()
    }

    func availableUpdate(for game: Game) -> UpdateCheck? {
        guard let check = updates[game.id], check.isUpdateAvailable,
              check.installedBuild == game.install.buildConfig,
              check.installedVersion == game.install.version else { return nil }
        return check
    }

    func canUpdate(_ game: Game) -> Bool {
        !isPreparingToQuit && downloads[game.id] == nil && GameUpdate.canUpdate(game.install) && game.isInstalled && !isRunning(game) && !isBusy(game) &&
            !cleaningFolders.contains(Self.folderKey(game.install.installPath))
    }

    /// The check every 30 minutes and after wake. It goes by the installs as
    /// last read, so a sleeping external drive stays asleep. With
    /// notifications on, a build not seen before has the installs read again
    /// (another launcher may have installed it meanwhile) and checked once
    /// more before it's announced.
    private func checkForUpdatesInBackground(force: Bool) async {
        guard !isPreparingToQuit, !backgroundWorkSuspended, !Task.isCancelled else { return }
        defer { scheduleAutomaticUpdates() }
        guard UserDefaults.standard.bool(forKey: BackgroundPreferences.notificationsKey) else {
            await checkForUpdates(force: force)
            return
        }
        guard await checkForUpdates(force: force, announces: false) else { return }
        let new = discoveredGames.compactMap { game -> (String, String)? in
            guard let latest = availableUpdate(for: game)?.latest.buildConfig,
                  confirmedUpdates[game.id] != latest else { return nil }
            return (game.id, latest)
        }
        guard !new.isEmpty, !isPreparingToQuit, !backgroundWorkSuspended, !Task.isCancelled else { return }
        scanOffMainThreadOnce()
        await scansFinished()
        // Refused only while another check runs; this one's turn comes next
        // time, so nothing is marked confirmed.
        guard await checkForUpdates(force: true) else { return }
        for (uid, build) in new { confirmedUpdates[uid] = build }
    }

    /// Asks Blizzard's version service which build is live. Cheap (one small
    /// request per game), throttled to every 15 minutes unless forced.
    /// `announces`: tell `updateChecked` what was found. Returns whether this
    /// call ran the check; a forced one that waits for a running check runs
    /// as that check's follow-up pass instead.
    @discardableResult
    func checkForUpdates(force: Bool = false, announces: Bool = true) async -> Bool {
        if !Task.isCancelled, force, let cancelled = stoppingBackgroundCheck {
            await cancelled.value
        }
        // Do not consume the throttle on startup before external drives are read.
        while let scan = scanOffMainThread { await scan.value }
        guard !isPreparingToQuit, !Task.isCancelled,
              updateCheckSchedule.request(force: force, announces: announces) else { return false }
        defer {
            updateCheckSchedule.cancel()
            scheduleAutomaticUpdates()
        }
        var announces = announces
        repeat {
            for game in discoveredGames where (game.family != .other || GameUpdate.canUpdate(game.install)) && game.isInstalled {
                do {
                    guard !Task.isCancelled else { return false }
                    let check = try await GameUpdate(install: game.install).check()
                    // A scan, uninstall or download can finish while the request is in flight.
                    guard !isPreparingToQuit, let current = discoveredGames.first(where: { $0.id == game.id }),
                          current.isInstalled, current.install.version == game.install.version,
                          current.install.buildConfig == game.install.buildConfig else { continue }
                    updates[game.id] = check
                    unconfirmedUpdates.remove(game.id)
                    // An update Waypoint is about to download itself needs no
                    // notification; outside the hours, it's announced as usual.
                    if downloads[game.id] == nil, announces,
                       !(check.isUpdateAvailable && automaticUpdates.allowsDownloads()
                         && willUpdateAutomatically(current, to: check.latest.buildConfig)) {
                        updateChecked?(current, check)
                    }
                    Log.info(.gameUpdate, "checked", nil, ["uid": game.id, "installed": game.install.version ?? "?",
                                                           "latest": check.latest.name, "update_available": check.isUpdateAvailable])
                } catch {
                    // Keep the last result: a check that fails right after
                    // wake must not hide a waiting update or offer Play.
                    guard !Task.isCancelled else { return false }
                    unconfirmedUpdates.insert(game.id)
                    Log.warning(.gameUpdate, "check_failed", nil, ["uid": game.id, "error": error])
                }
            }
            guard updateCheckSchedule.complete(), !isPreparingToQuit else { break }
            announces = announces || updateCheckSchedule.followUpAnnounces
        } while true
        return true
    }

    /// Downloads and installs the latest build; with `verify`, re-checks
    /// every file and repairs what's broken.
    func update(_ game: Game, verify: Bool = false) async {
        let volume = await Self.volumeUUID(game.install.installPath)
        guard !Task.isCancelled, canUpdate(game) else { return }
        defer { ProcessMemory.releaseFreed() }
        Log.info(.gameUpdate, "requested", nil, ["uid": game.id, "verify": verify])
        await startDownload(DownloadRequest(kind: .update, install: game.install,
            product: InstallableProduct.forProduct(game.install.productCode), target: updates[game.id]?.latest, verify: verify),
            volumeUUID: volume)
    }

    // MARK: Languages

    /// What switching `game` to `languages` downloads (with the update, when
    /// one is waiting), for the language sheet.
    func languageChangeSize(_ game: Game, to languages: GameLanguages) async throws -> UInt64 {
        defer { ProcessMemory.releaseFreed() }
        do {
            return try await GameUpdate(install: game.install).plan(target: updates[game.id]?.latest, languages: languages).downloadSize
        } catch {
            if !Task.isCancelled {
                Log.warning(.gameUpdate, "language_size_failed", nil, ["uid": game.id, "error": error])
            }
            throw error
        }
    }

    /// Switches `game` to other text and spoken languages: their files come
    /// down like an update's (with the update, when one is waiting), and the
    /// game is told (`.build.info`, WoW's Config.wtf, the launch locale).
    func changeLanguages(_ game: Game, to languages: GameLanguages) async {
        let volume = await Self.volumeUUID(game.install.installPath)
        guard canUpdate(game), languages != game.install.languages else { return }
        defer { ProcessMemory.releaseFreed() }
        Log.notice(.gameUpdate, "languages_requested", nil, ["uid": game.id, "text": languages.text, "speech": languages.speech,
                                                            "from_text": game.install.languages.text,
                                                            "from_speech": game.install.languages.speech])
        await startDownload(DownloadRequest(kind: .languages, install: game.install,
            product: InstallableProduct.forProduct(game.install.productCode), target: updates[game.id]?.latest, languages: languages),
            volumeUUID: volume)
    }

    // MARK: Installs

    private func refreshCatalog() async {
        let region = regionOverride ?? Region.preferred(games: games)
        guard !backgroundWorkSuspended, !Task.isCancelled, !isRefreshingCatalog,
              lastCatalogRegion != region || (lastCatalogAttempt.map({ Date().timeIntervalSince($0) > 15 * 60 }) ?? true) else { return }
        isRefreshingCatalog = true
        lastCatalogAttempt = Date()
        lastCatalogRegion = region
        defer {
            isRefreshingCatalog = false
            if Task.isCancelled { lastCatalogAttempt = nil }
        }
        do {
            let withoutArtwork = !askedForArtwork && ProductCatalog.shared.lacksArtwork
            try await ProductCatalog.shared.refresh(region: region, force: withoutArtwork)
            guard !Task.isCancelled, !backgroundWorkSuspended else { return }
            askedForArtwork = true
            catalogRevision += 1
            reload()
            downloadArtwork(region: region)
        } catch {
            guard !Task.isCancelled else { return }
            Log.warning(.library, "catalog_refresh_failed", nil, ["error": error])
        }
    }

    // MARK: Artwork

    /// Fetches the pictures and icons the catalog names for the games
    /// Waypoint knows, after launch and off the main thread; a row shows its
    /// own as soon as it has arrived. Those already here cost a look at the
    /// disk and no request, and one that failed isn't asked for again in
    /// this run.
    private func downloadArtwork(region: Region) {
        guard !backgroundWorkSuspended, showsArtwork, artworkDownload == nil else { return }
        let hashes = Set(InstallableProduct.all.compactMap(\.artwork).flatMap { [$0.keyArt, $0.icon].compactMap { $0 } })
            .subtracting(missingArtwork)
        guard !hashes.isEmpty else { return }
        let cache = artworkCache, removal = artworkRemoval
        artworkDownload = Task.detached(priority: .utility) { [weak self] in
            await removal?.value
            let failed = await cache.download(hashes, region: region) { _ in
                Task { @MainActor in self?.artworkArrived() }
            }
            await self?.artworkDownloadEnded(failed: failed, region: region, stopped: Task.isCancelled)
        }
    }

    private func artworkArrived() {
        artworkFiles = [:]
        artworkRevision += 1
    }

    private func artworkDownloadEnded(failed: Set<String>, region: Region, stopped: Bool) {
        artworkDownload = nil
        guard showsArtwork else { return }
        if !stopped { missingArtwork.formUnion(failed) }
        // Turned off and on again while it ran: it was stopped, so start over.
        if stopped { downloadArtwork(region: region) }
    }

    /// The picture and the icon the catalog has for a game, where they have
    /// been downloaded.
    func artwork(productCode: String) -> (picture: URL?, icon: URL?) {
        guard showsArtwork else { return (nil, nil) }
        _ = artworkRevision
        _ = catalogRevision
        let artwork = InstallableProduct.forProduct(productCode)?.artwork
        func downloaded(_ hash: String?) -> URL? {
            guard let hash else { return nil }
            if let file = artworkFiles[hash] { return file }
            guard let file = artworkCache.file(hash) else { return nil }
            artworkFiles[hash] = file
            return file
        }
        return (downloaded(artwork?.keyArt), downloaded(artwork?.icon))
    }

    /// Games Waypoint can install that aren't installed yet.
    var installable: [InstallableProduct] {
        _ = catalogRevision
        var products = InstallableProduct.available(for: regionOverride ?? Region.preferred(games: games))
        for request in downloads.values.compactMap(\.request) {
            if let product = request.product, !products.contains(where: { $0.uid == product.uid }) { products.append(product) }
        }
        return products.filter { product in
            !games.contains { $0.install.uid == product.uid } && !unreadGames.contains(product.uid) &&
            (downloads[installKey(for: product)] != nil || product.supportedPlatforms != [.windows] || WindowsTitle(rawValue: product.productCode).map { windowsCapabilities.isAnyEngineAvailable(for: $0) } == true)
        }
    }

    func installKey(for product: InstallableProduct) -> String { defaultPlatform(for: product).installKey(uid: product.uid) }
    func phase(of product: InstallableProduct) -> Phase { phase(uid: installKey(for: product)) }

    /// `phase(of:)` for the library's rows. An install that has just
    /// finished still counts as installing until its job is gone and its
    /// game is in the list: for that moment it is neither, and its row would
    /// drop back among the games on offer and return.
    func rowPhase(of product: InstallableProduct) -> Phase {
        let phase = phase(of: product)
        guard phase == .idle, let job = downloads[installKey(for: product)], case .completed = job.state else { return phase }
        return .updating(job.progress)
    }

    /// What an install would download, for the install sheet, and what an
    /// interrupted install into that folder already has.
    func installSize(_ product: InstallableProduct, folder: URL, region: Region,
                     languages: GameLanguages, platform requestedPlatform: InstallPlatform? = nil) async throws -> (download: UInt64, stored: UInt64) {
        let platform = requestedPlatform ?? defaultPlatform(for: product)
        defer { ProcessMemory.releaseFreed() }
        do {
            try await ProductCatalog.shared.validateDownload(product, region: region, platform: platform)
            let plan = try await GameInstaller(product: product, folder: folder, region: region, languages: languages, platform: platform).plan()
            return (plan.downloadSize, plan.storedBytes)
        } catch {
            if !Task.isCancelled {
                Log.warning(.install, "size_failed", nil, ["uid": product.uid, "path": folder.path, "error": error])
            }
            throw error
        }
    }

    /// The parent of the folder named `folderName` that a game already
    /// installed or downloading uses: another WoW edition's, which a new
    /// edition shares rather than downloading the data again elsewhere.
    func sharedFolderParent(named folderName: String, platform: InstallPlatform) -> URL? {
        // Offline ones too: the sheet then asks for their drive, rather
        // than making a second folder elsewhere.
        let installs = games.map(\.install) + downloads.values.compactMap(\.request).map(\.install)
        return installs.first { $0.platform == platform && URL(fileURLWithPath: $0.installPath).lastPathComponent == folderName }
            .map { URL(fileURLWithPath: $0.installPath, isDirectory: true).deletingLastPathComponent() }
    }

    /// `remembersFolder`: the folder was chosen in the install sheet, and is
    /// offered there first from now on, once the download starts.
    func install(_ product: InstallableProduct, folder: URL, region: Region, languages: GameLanguages,
                 platform requestedPlatform: InstallPlatform? = nil, remembersFolder: Bool = false,
                 keepsMacAwake: Bool = false, windowsEngine requestedEngine: WindowsEngine? = nil,
                 consentWindow: NSWindow? = nil) async -> Bool {
        let volume = await Self.volumeUUID(folder.path)
        guard !Task.isCancelled else { return false }
        let platform = requestedPlatform ?? defaultPlatform(for: product)
        defer { ProcessMemory.releaseFreed() }
        let uid = platform.installKey(uid: product.uid)
        let folderKey = Self.folderKey(folder.path)
        guard !isPreparingToQuit, downloads[uid] == nil, !isBusy(uid: uid), !uninstallingFolders.contains(folderKey), !cleaningFolders.contains(folderKey) else { return false }
        if platform == .windows, let title = WindowsTitle(rawValue: product.productCode) {
            let engine = requestedEngine ?? windowsEngine(for: title) ?? .wine
            guard await acceptGraphicsLicense(for: title, engine: engine, over: consentWindow) else { return false }
            guard !Task.isCancelled else { return false }
            if let requestedEngine, requestedEngine != windowsEngine(for: title) {
                var preferences = windowsEngines
                preferences.set(requestedEngine, for: title)
                windowsEngines = preferences
                windowsEngines.save()
                Log.notice(.app, "windows_engine_changed", nil, ["title": title.rawValue, "choice": requestedEngine.rawValue, "engine": requestedEngine.rawValue])
            }
        }
        if product.productCode == "hero" {
            guard !isBusy(uid: "heroes"), !isBusy(uid: "heroes@windows") else { return false }
        }
        Log.notice(.install, "requested", nil, ["uid": product.uid, "path": folder.path, "region": region.rawValue,
                                                "language": languages.text, "speech_language": languages.speech])
        if remembersFolder { rememberInstallFolder(folder.deletingLastPathComponent(), for: platform) }
        let install = product.install(at: folder, region: region, languages: languages,
            tagString: "\(platform.manifestTag) \(region.launchOptionValue) \(languages.text) text \(languages.speech) speech", platform: platform)
        Task {
            await startDownload(DownloadRequest(kind: .install, install: install, product: product), volumeUUID: volume,
                                keepsMacAwake: keepsMacAwake)
        }
        return true
    }

    /// The drive a download goes to, read off the main thread. Callers
    /// read it before their checks, so nothing changes between those and
    /// the download being queued.
    private static func volumeUUID(_ path: String) async -> String? {
        let folder = URL(fileURLWithPath: path)
        return await Task.detached(priority: .userInitiated) { InstallVolume.volumeUUID(at: folder) }.value
    }

    private func startDownload(_ request: DownloadRequest, volumeUUID: String?, keepsMacAwake: Bool = false,
                               automaticUpdate: Bool = false) async {
        var request = request
        request.volumeUUID = volumeUUID
        do {
            try downloadQueue.enqueue(request, keepsMacAwake: keepsMacAwake, automaticUpdate: automaticUpdate)
            phases.removeValue(forKey: request.key)
            if request.kind == .install, request.install.productCode == "hero" { selectHeroesEdition(request.install.platform) }
            await runDownload(uid: request.key)
        } catch {
            Log.error(.cdn, "enqueue_failed", nil, ["uid": request.key, "error": error])
            if automaticUpdate {
                // Background work reports in the row and logs, never in an
                // alert that steals focus. Leave this build for manual retry.
                phases[request.key] = .failed(errorMessage(error))
                if let build = request.target?.buildConfig {
                    automaticUpdates.skippedBuilds[request.key] = build
                    automaticUpdates.save()
                }
            } else if isUpdatingAll {
                // Update All can reach this game hours after it was chosen.
                NSAlert(error: error).runModal()
            } else { NSAlert(error: error).runModalInFront() }
        }
    }

    /// The folder chosen in the install sheet with Change…, offered there
    /// first from now on for `platform`'s games.
    private func rememberInstallFolder(_ folder: URL, for platform: InstallPlatform) {
        Task {
            let remembered = await Task.detached(priority: .utility) { InstallLocations.Remembered(at: folder) }.value
            InstallLocations().remember(remembered, for: platform)
            Log.info(.install, "folder_remembered", nil, ["platform": platform.rawValue, "path": remembered.path])
        }
    }

    /// A game installed outside the built-in folders (on another drive,
    /// say) is remembered like a located one: while its drive is away it
    /// stays in the library as disconnected, rather than offered again.
    private func rememberInstallLocation(_ install: ProductInstall) async {
        // Installed again where it was removed from the library: listed again.
        if locatedStore.restore(key: install.key, at: install.installPath) { locationsChanged(rescanning: false) }
        guard InstallLocations().isChosen(installPath: install.installPath) else { return }
        let url = URL(fileURLWithPath: install.installPath, isDirectory: true)
        let (location, game) = await Task.detached(priority: .utility) {
            (LocatedGames.Location(installedAt: url, install: install), GameCatalog.game(for: install))
        }.value
        // Listed at once, though the main thread doesn't read other drives.
        library.otherDriveGames[GameLibrary.factsKey(install)] = game
        locatedStore.record(location, installed: install.key)
        Log.info(.library, "install_location_remembered", nil, ["uid": install.key, "path": location.path])
        locationsChanged(rescanning: false)
    }

    /// Games an earlier version installed outside the built-in folders, and
    /// those Battle.net installed on another drive, are remembered as if
    /// installed now, each once, when its drive is connected and its files
    /// are there: when the drive is away, they stay listed as disconnected
    /// rather than offered again. Afterwards, Remove from Library and
    /// uninstalling forget them for good.
    private func rememberEarlierInstallLocations() {
        // One look at a time; one asked for meanwhile (a drive connected)
        // follows it.
        guard !backgroundWorkSuspended else { return }
        guard rememberingEarlierInstalls == nil else {
            remembersEarlierInstallsAgain = true
            return
        }
        let adoptedKey = "adoptedInstallLocations"
        let adopted = UserDefaults.standard.stringArray(forKey: adoptedKey) ?? []
        let library = library, known = locatedStore.locations(), chosen = InstallLocations()
        rememberingEarlierInstalls = Task {
            defer {
                rememberingEarlierInstalls = nil
                if remembersEarlierInstallsAgain {
                    remembersEarlierInstallsAgain = false
                    rememberEarlierInstallLocations()
                }
            }
            let (found, considered) = await Task.detached(priority: .utility) {
                let mounted = InstallVolume.mountedPaths()
                // Battle.net's records don't say which drive a game is on;
                // one on the startup disk is never away.
                let battleNet = library.battleNetInstalls().filter { InstallVolume.isOnOtherDrive($0.installPath, mounted: mounted) }
                let installs = (library.stateStore.standaloneInstalls() + battleNet).filter {
                    chosen.isChosen(installPath: $0.installPath) && !adopted.contains("\($0.key)|\($0.installPath)")
                }
                let found = LocatedGames.unremembered(installs, known: known, chosen: chosen)
                let paths = Set(found.map(\.path))
                // Each looked at once: what's remembered now, or was
                // already. One whose drive isn't connected, or that isn't on
                // disk, is looked at again next time.
                let considered = installs.filter { install in
                    let path = URL(fileURLWithPath: install.installPath).standardizedFileURL.path
                    return paths.contains(path) || known.contains { $0.contains(path) }
                }
                return (found, considered.map { "\($0.key)|\($0.installPath)" })
            }.value
            if !considered.isEmpty {
                let now = UserDefaults.standard.stringArray(forKey: adoptedKey) ?? []
                UserDefaults.standard.set(now + considered.filter { !now.contains($0) }, forKey: adoptedKey)
            }
            guard !found.isEmpty else { return }
            for location in found { locatedStore.record(location, installed: nil) }
            Log.notice(.library, "earlier_install_locations_remembered", nil, ["paths": found.map(\.path).joined(separator: ",")])
            locationsChanged()
        }
    }

    private func runDownload(uid: String) async {
        defer { scheduleAutomaticUpdates() }
        let request = downloads[uid]?.request
        let wasAutomatic = downloads[uid]?.isAutomaticUpdate == true
        let result = await downloadQueue.run(key: uid)
        if wasAutomatic, case .failed = result, let build = request?.target?.buildConfig {
            automaticUpdates.skippedBuilds[uid] = build
            automaticUpdates.save()
        }
        if result == .completed {
            if let request {
                if request.kind == .install { await rememberInstallLocation(request.install) }
                let folder = Self.folderKey(request.install.installPath)
                gamesNeedingStorageRecovery.subtract(games.filter { Self.folderKey($0.install.installPath) == folder }.map(\.id))
            }
            reload()
            requestBackgroundCheck(force: true)
        }
    }

    func canPauseDownload(uid: String) -> Bool { downloads[uid]?.canPause == true && !isUninstalling(uid: uid) }

    func pauseDownload(uid: String) {
        takeManualControl(of: uid)
        downloads[uid]?.pauseByPerson()
    }

    func downloadBytesPerSecond(uid: String) -> Double? { downloads[uid]?.bytesPerSecond }

    func keepsMacAwake(uid: String) -> Bool { downloads[uid]?.keepsMacAwake == true }

    func toggleKeepAwake(uid: String) {
        guard let job = downloads[uid], job.canPause || job.canResume else { return }
        job.keepsMacAwake.toggle()
    }

    func canCancelDownload(uid: String) -> Bool { downloads[uid]?.canCancel == true && !isUninstalling(uid: uid) }

    /// The scheduler's download, or one the person took over from it:
    /// canceling it skips that version.
    func isAutomaticDownload(uid: String) -> Bool {
        downloads[uid].map { $0.isAutomaticUpdate || $0.isTakenOverFromSchedule } ?? false
    }

    /// A new install's download, rather than an update of an installed game.
    func isInstallDownload(uid: String) -> Bool { downloads[uid]?.request?.kind == .install }

    /// Stop tracking a paused job. Its verified data stays available for a
    /// later install/update; no writer is active when canCancel is true.
    func cancelDownload(uid: String) {
        guard canCancelDownload(uid: uid) else { return }
        skipAutomaticUpdate(of: uid)
        guard discardDownload(uid: uid) else { return }
        reload()
        phases.removeValue(forKey: uid)
        Log.notice(.cdn, "cancelled", "keeping downloaded data", ["uid": uid])
    }

    /// An install that never finished, which cancelling can also clear away.
    struct UnfinishedInstall {
        var name: String
        /// What would go to the Trash, or (`unfinishedStorage`) be deleted.
        var plan: UninstallPlan
        fileprivate var uninstaller: GameUninstaller
    }

    /// The install behind `uid`, when cancelling it can offer to clear away
    /// what it downloaded: a paused or failed install of a game that isn't
    /// on disk. Into a folder other WoW versions share, what it added to
    /// their storage is deleted rather than trashed. Nil for updates and
    /// language changes, whose data is the installed game's own, while
    /// another download uses the folder, and when nothing in the folder is
    /// plainly this install's (see `GameUninstaller.unfinishedPlan`).
    func unfinishedInstall(uid: String) -> UnfinishedInstall? {
        guard canCancelDownload(uid: uid), let request = downloads[uid]?.request, request.kind == .install else { return nil }
        let folder = Self.folderKey(request.install.installPath)
        guard !uninstallingFolders.contains(folder), !cleaningFolders.contains(folder),
              !downloads.keys.contains(where: { $0 != uid && jobFolders[$0] == folder }) else { return nil }
        let name = request.product?.displayName ?? GameCatalog.displayName(for: request.install)
        // Other downloads count as games too: one into a folder inside this
        // one keeps the folder from going.
        let others = discoveredGames.map(\.install) + downloads.filter { $0.key != uid }.values.compactMap(\.request).map(\.install)
        let uninstaller = GameUninstaller(install: request.install, displayName: name, keepsUserFiles: true, otherInstalls: others)
        guard let plan = try? uninstaller.unfinishedPlan() else { return nil }
        return UnfinishedInstall(name: name, plan: plan, uninstaller: uninstaller)
    }

    /// Cancels an install that never finished and moves what it downloaded
    /// to the Trash. Checks again that it is one: if anything changed since
    /// the question was asked, nothing happens and the download stays.
    func cancelDownloadMovingToTrash(uid: String, in window: NSWindow?) async {
        guard let install = unfinishedInstall(uid: uid), let request = downloads[uid]?.request else { return }
        let folder = Self.folderKey(install.plan.root.path)
        uninstallingFolders.insert(folder)
        // Inside a storage other games share, it's deleted rather than trashed.
        let deletes = install.plan.deletesSharedDownload
        phases[uid] = .uninstalling(deletes ? "Deleting…" : "Moving to the Trash…")
        Log.notice(.cdn, "cancel_requested", deletes ? "deleting downloaded data" : "moving downloaded data to the Trash",
                   ["uid": uid, "path": folder])
        var failure: Error?
        do {
            // Only on the drive the download started on: another one by the
            // same name holds someone else's files. Reads the disk.
            let path = request.install.installPath, volumeUUID = request.volumeUUID
            try await Task.detached { try InstallVolume.ensureConnected(path, volumeUUID: volumeUUID) }.value
            try await install.uninstaller.removeUnfinished()
        } catch {
            failure = error
        }
        // Either way the row is the download's again: gone with it, or back
        // to paused or failed.
        uninstallingFolders.remove(folder)
        phases.removeValue(forKey: uid)
        if let failure {
            Log.error(.cdn, "cancel_failed", "downloaded data stays", ["uid": uid, "error": failure])
            // What to do first, then that nothing changed.
            let alert = NSAlert()
            alert.messageText = "Waypoint couldn’t remove \(install.name)’s download"
            alert.informativeText = "\(cancelFailureReason(failure, folder: folder))\n\nNothing was removed, and the download is still there to resume or cancel."
            // Not on a window closed meanwhile: a sheet would bring it back.
            if let window, window.isVisible { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
            return
        }
        discardDownload(uid: uid, inFront: false)
        reload()
        Log.notice(.cdn, "cancelled", deletes ? "deleted downloaded data" : "moved downloaded data to the Trash", ["uid": uid])
    }

    /// Why removing a download failed, as what to do: the running game in
    /// its folder by name, when that's what stopped it.
    private func cancelFailureReason(_ error: Error, folder: String) -> String {
        if case UninstallError.gameRunning = error,
           let running = discoveredGames.first(where: { Self.folderKey($0.install.installPath) == folder && isRunning($0) }) {
            return "Quit \(running.displayName) first. They share files."
        }
        let text = errorMessage(error)
        return text.last.map { ".!?".contains($0) } == true ? text : text + "."
    }

    func canResumeDownload(uid: String) -> Bool {
        guard !isPreparingToQuit, let job = downloads[uid], job.canResume,
              !isUninstalling(uid: uid), !games.contains(where: { $0.id == uid && $0.isOffline }),
              let install = job.request?.install else { return false }
        guard !running.isEmpty else { return true }
        if job.request?.canStageDuringGameplay == true { return true }
        guard !running.contains(uid) else { return false }
        let folder = Self.folderKey(install.installPath)
        return !discoveredGames.contains { isRunning($0) && Self.folderKey($0.install.installPath) == folder }
    }

    func resumeDownload(uid: String) async {
        guard canResumeDownload(uid: uid) else { return }
        if isPlaying, let job = downloads[uid], var request = job.request, request.canStageDuringGameplay {
            if isAutomaticDownload(uid: uid), let game = games.first(where: { $0.id == uid }) {
                request.install = game.install
                if let latest = availableUpdate(for: game)?.latest { request.target = latest }
                else if job.request?.install.buildConfig != game.install.buildConfig { request.target = nil }
            }
            guard job.enableGameplayContinuation(updating: request) else { return }
        } else if isAutomaticDownload(uid: uid), let job = downloads[uid], let game = games.first(where: { $0.id == uid }) {
            let installChanged = job.request?.install != game.install
            let liveBuildChanged = availableUpdate(for: game).map { $0.latest.buildConfig != job.request?.target?.buildConfig } ?? false
            if installChanged || liveBuildChanged {
                Log.notice(.gameUpdate, "update_now_replans", nil, ["uid": uid, "installChanged": installChanged])
                guard discardDownload(uid: uid) else { return }
                if availableUpdate(for: game) == nil { await checkForUpdates(force: true, announces: false) }
                guard let current = games.first(where: { $0.id == uid }), availableUpdate(for: current) != nil,
                      automaticFolderIsAvailable(for: current) else { return }
                await update(current)
                return
            }
        }
        takeManualControl(of: uid)
        defer { ProcessMemory.releaseFreed() }
        Log.notice(.cdn, "resume_requested", nil, ["uid": uid])
        await runDownload(uid: uid)
    }

    /// `inFront: false` after slow work (moving to the Trash, uninstalling),
    /// when the user may have moved on to another app.
    @discardableResult
    private func discardDownload(uid: String, inFront: Bool = true) -> Bool {
        do { try downloadQueue.remove(key: uid); return true }
        catch {
            let alert = NSAlert(error: error)
            if inFront { alert.runModalInFront() } else { alert.runModal() }
            return false
        }
    }

    var hasActiveDownloads: Bool { downloadQueue.hasActiveJobs }
    var downloadRecoveryError: String? {
        downloadQueue.restoreErrors.first.map { "Some unfinished downloads could not be restored. \($0)" }
    }

    func prepareToQuit() async -> Bool {
        isPreparingToQuit = true
        automaticUpdateTimer?.invalidate()
        automaticUpdateTimer = nil
        do {
            try await downloadQueue.pauseAll()
            return true
        } catch {
            isPreparingToQuit = false
            scheduleAutomaticUpdates()
            NSAlert(error: error).runModalInFront()
            return false
        }
    }

    // MARK: Uninstalling

    /// Whether `game` can be uninstalled now: it's on disk, and nothing in
    /// its folder is running, busy or has a download to resume (a paused
    /// WoW install keeps its data in the shared storage).
    func canUninstall(_ game: Game) -> Bool {
        let folder = Self.folderKey(game.install.installPath)
        let neighbours = discoveredGames.filter { Self.folderKey($0.install.installPath) == folder }
        return game.isInstalled && !isBusy(game) && !isRunning(game) && !cleaningFolders.contains(folder) &&
            !neighbours.contains { isRunning($0) || isBusy(uid: $0.id) } &&
            !downloads.keys.contains { $0 != game.id && jobFolders[$0] == folder }
    }

    /// The other game in `game`'s folder that keeps it from being
    /// uninstalled now, by name, for saying so: one that's running, or has
    /// a download in progress or paused. Nil when there's none, or when
    /// something passing is in the way (a launch, an uninstall, space being
    /// freed).
    func uninstallBlocker(_ game: Game) -> (name: String, isRunning: Bool)? {
        let folder = Self.folderKey(game.install.installPath)
        if let running = discoveredGames.first(where: { $0.id != game.id && Self.folderKey($0.install.installPath) == folder && isRunning($0) }) {
            return (running.displayName, true)
        }
        // A download's phase, not an uninstall's shown over a failed one.
        guard let uid = downloads.keys.sorted().first(where: { $0 != game.id && jobFolders[$0] == folder && !isUninstalling(uid: $0) }),
              let request = downloads[uid]?.request else { return nil }
        return (request.product?.displayName ?? GameCatalog.displayName(for: request.install), false)
    }

    private func isUninstalling(uid: String) -> Bool {
        if case .uninstalling = phases[uid] { true } else { false }
    }

    /// What uninstalling `game` takes away, for the confirmation, and how.
    func uninstaller(for game: Game, keepingUserFiles: Bool) -> GameUninstaller {
        GameUninstaller(install: game.install, displayName: game.displayName, keepsUserFiles: keepingUserFiles,
                        otherInstalls: discoveredGames.filter { $0.id != game.id }.map(\.install))
    }

    /// Moves `game` to the Trash and forgets it; with `keepingUserFiles`, a
    /// WoW version's add-ons, settings and screenshots stay. A WoW version
    /// that shared its folder then frees what only it used in the shared
    /// storage.
    func uninstall(_ game: Game, keepingUserFiles: Bool) async {
        guard canUninstall(game) else { return }
        let folder = Self.folderKey(game.install.installPath)
        uninstallingFolders.insert(folder)
        // Shows over a failed download's state (and keeps it from resuming)
        // until the job goes with the game.
        phases[game.id] = .uninstalling("Moving to the Trash…")
        Log.notice(.install, "uninstall_requested", nil, ["uid": game.id, "path": folder, "keep_user_files": keepingUserFiles])
        let uninstaller = uninstaller(for: game, keepingUserFiles: keepingUserFiles)
        let plan: UninstallPlan
        do {
            plan = try await uninstaller.remove()
        } catch {
            uninstallingFolders.remove(folder)
            Log.error(.install, "uninstall_failed", nil, ["uid": game.id, "error": error])
            phases[game.id] = .failed(errorMessage(error))
            reload()
            // On another drive, it is read again off the main thread.
            await scansFinished()
            let gone = !games.contains(where: { $0.id == game.id })
            if gone || downloads[game.id] != nil {
                // No row can say it: the game is gone all the same (putting it
                // back failed), or its row shows a failed download's message.
                phases.removeValue(forKey: game.id)
                if gone {
                    discardDownload(uid: game.id, inFront: false)
                    forgetAutomaticUpdates(for: game.id)
                }
                NSAlert(error: error).runModal()
            }
            return
        }
        discardDownload(uid: game.id, inFront: false)
        uninstallingFolders.remove(folder)
        if !keepingUserFiles, let title = WindowsTitle.forInstall(game.install) {
            var preferences = windowsEngines
            preferences.clearSticky(for: title)
            if preferences != windowsEngines {
                windowsEngines = preferences
                windowsEngines.save()
            }
        }
        var cleanupError: Error?
        if plan.sharesStorage && CASCStorageCleaner.reclaimsSpace {
            // Network fetches can make this take minutes: the other versions
            // stay playable (not updatable), and only this row waits.
            cleaningFolders.insert(folder)
            phases[game.id] = .uninstalling("Freeing up space…")
            do {
                let result = try await uninstaller.cleanSharedStorage()
                Log.notice(.install, "uninstall_storage_cleaned", nil, ["uid": game.id, "reclaimed_bytes": result.reclaimedBytes])
            } catch {
                Log.warning(.install, "uninstall_storage_kept", nil, ["uid": game.id, "error": error])
                cleanupError = error
            }
            cleaningFolders.remove(folder)
        }
        phases.removeValue(forKey: game.id)
        updates.removeValue(forKey: game.id)
        forgetAutomaticUpdates(for: game.id)
        // Its place in the library goes with it: installed again, it comes
        // last like any new game. HotS keeps it while its other edition stays.
        if !discoveredGames.contains(where: { $0.install.uid == game.install.uid && $0.id != game.id }) {
            libraryOrder.removeAll { $0 == game.install.uid }
        }
        // Forgotten where it was remembered (installed on another drive, or
        // located there), before its drive can be ejected and the game
        // kept as offline.
        if locatedStore.forget(key: game.install.key, at: game.install.installPath) { locationsChanged(rescanning: false) }
        library.otherDriveGames.removeValue(forKey: GameLibrary.factsKey(game.install))
        reload()
        // What else a remembered location there holds is read again.
        if library.located.locations.contains(where: { $0.contains(game.install.installPath) }) { scanOffMainThreadOnce() }
        if cleanupError != nil {
            let alert = NSAlert()
            alert.messageText = "\(game.displayName) is uninstalled, but the space it used in “\(plan.root.lastPathComponent)” isn’t free yet"
            // The cause stays in the log: none of them is the user's to fix here.
            alert.informativeText = "It’s freed the next time another game in that folder updates."
            alert.runModal()
        }
    }

    private static func folderKey(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    private func phase(uid: String) -> Phase {
        if isUninstalling(uid: uid) { return phases[uid]! }
        guard let job = downloads[uid] else { return phases[uid] ?? .idle }
        switch job.state {
        case .ready, .running: return .updating(job.progress)
        case .pausing: return .pausing(job.progress)
        case .paused: return .paused(job.progress)
        case .failed(let message): return .failed(message)
        case .completed: return .idle
        }
    }

    private func isBusy(uid: String) -> Bool {
        switch phase(uid: uid) {
        case .signingIn, .preparingWindows, .launching, .updating, .pausing, .paused, .uninstalling: true
        default: false
        }
    }

    func phase(of game: Game) -> Phase { phase(uid: game.id) }

    /// Also while another game is uninstalled from its folder.
    func isBusy(_ game: Game) -> Bool {
        isBusy(uid: game.id) || uninstallingFolders.contains(Self.folderKey(game.install.installPath))
    }

    /// Only one sign-in at a time: the login window and the hidden web view
    /// each serve a single request.
    var isSigningIn: Bool {
        isAddingAccount || isManagingSavedLogin || phases.values.contains {
            switch $0 { case .signingIn, .preparingWindows: true; default: false }
        }
    }

    private func canPlayDuringDownload(_ game: Game) -> Bool {
        guard isNativeWoW(game), game.isInstalled, let request = downloads[game.id]?.request,
              !uninstallingFolders.contains(Self.folderKey(game.install.installPath)) else { return false }
        return request.kind == .update || request.kind == .languages
    }

    func isSupported(_ game: Game) -> Bool {
        if let title = WindowsTitle.forInstall(game.install) {
            return game.isInstalled && windowsCapabilities.isAnyEngineAvailable(for: title)
        }
        return game.isSupported
    }

    func canPlay(_ game: Game) -> Bool {
        !(isNativeWoW(game) && downloadQueue.wowPlayGate.isApplying) &&
            !isPreparingToQuit && isSupported(game) && !isRunning(game) && (!isBusy(game) || canPlayDuringDownload(game)) && !isSigningIn &&
            // WoW editions share one launch preference slot. Other games
            // can start while a WoW client consumes its handoff.
            !(isNativeWoW(game) && (isFindingWoWAccounts || games.contains { isNativeWoW($0) && phases[$0.id] == .launching }))
    }

    /// `forceSignIn` skips the saved token, for when the game rejects it.
    /// `accountID`: Play As, another saved account for this launch only; the
    /// active one stays active.
    func play(_ game: Game, forceSignIn: Bool = false, as accountID: String? = nil) async {
        guard canPlay(game) else { return }
        let title = WindowsTitle.forInstall(game.install)
        var engine = title.flatMap { windowsEngine(for: $0) } ?? .wine
        if let title, title.usesAppleGraphics(for: engine), !hasAcceptedGraphicsLicense(for: title, engine: engine) {
            guard await acceptGraphicsLicense(for: title, engine: engine, over: NSApp.keyWindow) else { return }
            guard canPlay(game) else { return }
            engine = windowsEngine(for: title) ?? .wine
            if title.usesAppleGraphics(for: engine), !hasAcceptedGraphicsLicense(for: title, engine: engine) { return }
        }
        let account: Account?
        if let accountID {
            guard let other = accountList[accountID] else { return }
            account = other
        } else {
            account = activeAccount
        }
        Log.info(.launch, "requested", nil, ["uid": game.id, "version": game.install.version ?? "?",
                                             "force_sign_in": forceSignIn, "play_as": accountID != nil])
        if !canPlayDuringDownload(game), !discardDownload(uid: game.id) { return }
        do {
            let screen = NSScreen.main ?? NSScreen.screens.first
            let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let mode = CGDisplayCopyDisplayMode(displayID)
            let display = mode.map { WindowsDisplay(width: $0.pixelWidth, height: $0.pixelHeight,
                                                    framesPerSecond: screen?.maximumFramesPerSecond ?? 60) }
            var plan = try GameLauncher.plan(for: game, region: regionOverride, display: display, windowsEngine: engine)
            if plan.isWindows { phases[game.id] = .preparingWindows(nil) }
            else { phases[game.id] = .signingIn }
            if isNativeWoW(game) {
                // Yield this folder before any sign-in wait. If a local commit
                // already began, let its checkpoint and build records finish.
                let folder = Self.folderKey(game.install.installPath)
                let jobs = downloads.values.filter {
                    !$0.continuesDuringGameplay && $0.request.map { Self.folderKey($0.install.installPath) == folder } == true && ($0.canPause || $0.state == .pausing)
                }
                for job in jobs { job.pauseForGameplay() }
                for job in jobs { await job.waitUntilStopped() }
                let initialPlan = plan
                try await Task.detached { try GameLauncher.checkForUnfinishedUpdate(initialPlan) }.value
            }
            var activeEngine = engine
            let session: WindowsGameSession?
            do {
                session = try await GameLauncher.prepareWindows(plan) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, case .preparingWindows = self.phases[game.id] else { return }
                        self.phases[game.id] = .preparingWindows(progress.completedFiles == progress.totalFiles ? nil : progress)
                    }
                }
            } catch {
                // Before game handoff: if Mach9 has never been initialized for this
                // title (so no Mach9 saves can be hidden) and Wine is usable without
                // prompting, fall back to Wine instead of stranding Play on a failed
                // Mach9 download or setup. Never retry after cancellation or busy.
                if plan.isWindows, engine == .mach9, let title,
                   WindowsRuntime.canFallbackToWine(after: error),
                   windowsCapabilities.isAvailable(title, for: .wine),
                   hasAcceptedGraphicsLicense(for: title, engine: .wine),
                   await Task.detached(priority: .userInitiated, operation: {
                       !WindowsRuntime.hasInitializedPrefix(for: title, engine: .mach9)
                   }).value {
                    Log.warning(.launch, "mach9_prepare_fallback", nil, ["uid": game.id, "error": error])
                    activeEngine = .wine
                    plan = try GameLauncher.plan(for: game, region: regionOverride, display: display, windowsEngine: .wine)
                    phases[game.id] = .preparingWindows(nil)
                    session = try await GameLauncher.prepareWindows(plan) { [weak self] progress in
                        Task { @MainActor in
                            guard let self, case .preparingWindows = self.phases[game.id] else { return }
                            self.phases[game.id] = .preparingWindows(progress.completedFiles == progress.totalFiles ? nil : progress)
                        }
                    }
                } else {
                    throw error
                }
            }
            phases[game.id] = .signingIn
            let isHearthstone = !plan.isWindows && plan.codename == InstallableProduct.hearthstone.codename
            if isHearthstone {
                // The previous game may have quit just after writing its
                // last log line. Apply its result before reading the vault.
                await hearthstoneLoginCheck?.value
                guard !isPreparingToQuit, !Task.isCancelled else {
                    phases[game.id] = .idle
                    return
                }
            }
            let monitorsWoW = !plan.isWindows && plan.codename == "WoW"
            if monitorsWoW {
                // A quick relaunch must consume the previous client's final log
                // before replacing its shared preferences or truncating its log.
                for (uid, capture) in wowLogCaptures where uid == game.id || RunningProcesses.executablePath(of: capture.pid) == nil {
                    await capture.task.value
                }
                finishExitedWoWLogins()
                while let check = wowResultCheck { await check.value }
                guard !isPreparingToQuit, !Task.isCancelled else { phases[game.id] = .idle; return }
            }
            let cached = forceSignIn ? nil : account.flatMap { tokenVault.token(account: $0.id, codename: plan.codename) }
            let recovery = isHearthstone ? hearthstoneLoginRecovery : (monitorsWoW ? wowLoginState.recovery : nil)
            let next = recovery?.nextPlay(cached: cached, region: plan.region)
                ?? cached.map(GameLoginRecovery.Play.useCached) ?? .signIn(replacing: nil)
            // If a fresh WoW sign-in was itself rejected, ordinary Play opens
            // the interactive form so saved credentials can't repeat that loop.
            let interactive = monitorsWoW && next == .signInAgain
            let choice: GameLoginRecovery.Play = interactive ? .signIn(replacing: cached) : next
            let signIn: LaunchSignIn
            let rejected: LoginToken?
            let usedCache: Bool
            switch choice {
            case .signInAgain:
                phases[game.id] = .failed(hearthstoneSignInHint(for: account))
                return
            case .useCached(let cached):
                Log.info(.auth, "token", nil, ["source": "keychain", "codename": plan.codename])
                signIn = LaunchSignIn(token: cached, saved: true)
                rejected = nil
                usedCache = true
            case .signIn(let replacing):
                rejected = replacing
                usedCache = false
                let reauthenticate = forceSignIn || replacing != nil
                guard let fresh = await signInForLaunch(plan, game: game, account: account,
                                                        activate: accountID == nil, forceSignIn: reauthenticate,
                                                        requireSameAccount: (isHearthstone || monitorsWoW) && reauthenticate, interactive: interactive) else {
                    if phases[game.id] == .signingIn {
                        Log.notice(.auth, "sign_in_cancelled", nil, ["uid": game.id])
                        phases[game.id] = .idle
                    }
                    return
                }
                if isHearthstone, fresh.token == replacing {
                    hearthstoneLoginRecovery.reject(fresh.token, region: plan.region, needsManualSignIn: true)
                    phases[game.id] = .failed(hearthstoneSignInHint(for: account))
                    return
                }
                if monitorsWoW, reauthenticate, fresh.saved {
                    wowLoginState.reauthenticated(fresh.token, region: plan.region)
                }
                signIn = fresh
            }
            let token = signIn.token
            if plan.codename == "WoW", !plan.isWindows {
                plan.gameAccount = wowAccountStore.launchAccount(for: token, uid: game.id, region: plan.region)
                plan.keepsStoredGameAccount = plan.gameAccount == nil
                    && wowAccountStore.defersToBattleNet(for: token, uid: game.id, region: plan.region)
                if plan.gameAccount == nil, wowAccountStore.selected(owner: token.accountID, uid: game.id, region: plan.region) != nil {
                    // Gone from the account at the last lookup: WoW chooses.
                    Log.notice(.launch, "wow_account_unavailable", nil, ["uid": game.id])
                }
            }
            phases[game.id] = .launching
            if let session {
                let pid = try await GameLauncher.launchWindows(plan, token: token, session: session, gameName: game.displayName)
                if let title { recordWindowsLaunch(activeEngine, for: title) }
                windowsSessions[game.id] = session
                observeWindowsExit(pid: pid, game: game)
                Task { [weak self] in await self?.revealWindowsGame(game) }
            } else {
                let otherLauncher = if isHearthstone {
                    await Task.detached(priority: .utility) { Self.hasOtherBattleNetLauncher() }.value
                } else { false }
                if isHearthstone, isPreparingToQuit || Task.isCancelled {
                    phases[game.id] = .idle
                    return
                }
                let launchedAt = Date()
                let pid: Int32
                if monitorsWoW {
                    pid = try await downloadQueue.wowPlayGate.launch {
                        try await GameLauncher.launch(plan, token: token, gameName: game.displayName)
                    }
                } else { pid = try await GameLauncher.launch(plan, token: token, gameName: game.displayName) }
                if monitorsWoW, signIn.saved {
                    observeWoWLogin(pid: pid, game: game, plan: plan, token: token, usedCache: usedCache)
                } else if isHearthstone {
                    if hearthstoneSignInFailure != nil { hearthstoneSignInFailure = nil }
                    observeHearthstoneLogin(pid: pid, game: game, plan: plan, launchedAt: launchedAt, signIn: signIn,
                                            usedCache: usedCache, replacing: rejected, otherLauncherAtHandoff: otherLauncher)
                }
            }
            UserDefaults.standard.set(game.id, forKey: Self.lastPlayedKey)
            if let title = WindowsTitle.forInstall(game.install), title != .heroes, let session {
                // A Wine process may stall before creating its first window.
                // Keep the process tracked to prevent duplicate launches, but
                // don't present that as a completed launch.
                let result = await waitForWindowsWindow(game, title: title)
                guard !Task.isCancelled else { return }
                refreshRunning()
                Log.info(.launch, result == .created ? "window_created" : "window_missing", nil,
                         ["uid": game.id, "reason": result.rawValue])
                phases[game.id] = result == .created ? .idle : .failed(result == .stalled
                    ? "The game has not opened a window. If its process is still running, quit it in Activity Monitor before trying again."
                    : "The game exited before opening a window.")
                if result == .stalled { watchForLateWindowsWindow(game, title: title, session: session) }
                // A stalled launch isn't play (`isPlaying`): updates go on.
                scheduleAutomaticUpdates()
                return
            }
            // Keep "launching" until the game shows up in the running list.
            try? await Task.sleep(for: .seconds(4))
            refreshRunning()
            Log.info(.launch, "running_check", nil, ["uid": game.id, "running": running.contains(game.id)])
            phases[game.id] = .idle
        } catch {
            if case LaunchError.recoverableWoWUpdate = error { gamesNeedingStorageRecovery.insert(game.id) }
            Log.error(.launch, "failed", nil, ["uid": game.id, "error": error])
            phases[game.id] = .failed(errorMessage(error))
        }
    }

    func recoverWoWUpdate(for game: Game) async {
        guard canPlay(game), gamesNeedingStorageRecovery.remove(game.id) != nil else { return }
        let root = URL(fileURLWithPath: game.install.installPath)
        phases[game.id] = .updating(nil)
        do {
            let repair: @Sendable () async throws -> Void = {
                try await Task.detached(priority: .userInitiated) { try GameLauncher.recoverWoWUpdate(at: root) }.value
            }
            try await downloadQueue.wowPlayGate.whileApplying(repair)
            phases[game.id] = .idle
            reload()
        } catch {
            phases[game.id] = .failed("Couldn’t recover the interrupted update. Finish the update or choose Verify Files. \(errorMessage(error))")
        }
    }

    private func hearthstoneSignInHint(for account: Account?) -> String {
        guard let account, activeAccount?.id != account.id else {
            return "Choose Sign In Again and Play from the game menu."
        }
        return "Switch to \(account.displayName), then choose Sign In Again and Play."
    }

    func showsHearthstoneSignInFailure(for game: Game) -> Bool {
        hearthstoneSignInFailure?.uid == game.id && isRunning(game)
    }

    private nonisolated static func hasOtherBattleNetLauncher() -> Bool {
        let processes = RunningProcesses.executables()
        if !BattleNet.running(in: processes).isEmpty || processes.contains(where: { $0.path.hasSuffix("/waypoint-cli") }) {
            return true
        }
        var bundleIDs: Set = ["dev.waypoint.launcher", "dev.waypoint.windows-preview"]
        if let current = Bundle.main.bundleIdentifier { bundleIDs.insert(current) }
        return bundleIDs.contains { bundleID in
            NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains {
                $0.processIdentifier != getpid()
            }
        }
    }

    private func observeHearthstoneLogin(pid: pid_t, game: Game, plan: LaunchPlan, launchedAt: Date, signIn: LaunchSignIn,
                                         usedCache: Bool, replacing rejected: LoginToken?, otherLauncherAtHandoff: Bool) {
        let token = signIn.token
        hearthstoneLoginCheck = Task { [weak self] in
            let observation = await Task.detached(priority: .utility) {
                await HearthstoneLogin.check(pid: pid, in: plan.workingDirectory, launchedAt: launchedAt,
                                             options: LaunchOptions(gameKey: plan.codename), token: token, region: plan.region,
                                             otherLauncherAtHandoff: otherLauncherAtHandoff,
                                             hasOtherLauncher: Self.hasOtherBattleNetLauncher)
            }.value
            var fields: [String: Any] = [
                "region": plan.region.rawValue, "pid": pid, "game_build": game.install.version ?? "?",
                "outcome": observation.outcome?.rawValue ?? "inconclusive", "cached": usedCache,
                "recovery_eligible": observation.permitsRecovery,
            ]
            if let matches = observation.handoffMatches { fields["handoff_matches"] = matches }
            if let other = observation.otherLauncher { fields["other_launcher"] = other }
            Log.info(.auth, "hearthstone_login_observed", nil, fields)

            guard let self, self.accountList[token.accountID] != nil else { return }
            self.hearthstoneLoginRecovery.record(observation, for: token, region: plan.region, usedCache: usedCache,
                                                 saved: signIn.saved, replacing: rejected)
            if observation.permitsRecovery { self.hearthstoneSignInFailure = (game.id, pid) }
        }
    }

    func needsWoWSignIn(for game: Game) -> Bool {
        guard isNativeWoW(game), let account = activeAccount else { return false }
        let region = regionOverride ?? game.install.region.flatMap(Region.init(rawValue:)) ?? .us
        return wowLoginState.recovery.hasRejection(owner: account.id, region: region)
    }

    private func cancelWoWLogCaptures(owner: String) {
        for (uid, capture) in wowLogCaptures where capture.owner == owner {
            capture.task.cancel()
            wowLogCaptures[uid] = nil
        }
    }

    private func observeWoWLogin(pid: pid_t, game: Game, plan: LaunchPlan, token: LoginToken, usedCache: Bool) {
        let uid = game.id
        wowLogCaptures[uid]?.task.cancel()
        wowLoginState.attempts[uid] = nil
        let task = Task {
            let capture = await WoWLoginAttempt.capture(pid: pid, in: plan.workingDirectory,
                                                        token: token, region: plan.region, usedCache: usedCache)
            guard !Task.isCancelled else { return }
            wowLogCaptures[uid] = nil
            Log.info(.auth, "wow_login_log", nil, ["uid": uid, "pid": pid, "verified_writer": capture != nil])
            guard let capture, accountList[capture.owner] != nil else { return }
            wowLoginState.attempts[uid] = capture
            finishExitedWoWLogins()
        }
        wowLogCaptures[uid] = (pid, token.accountID, task)
    }

    /// The game flushes Connection.log on exit. A saved receipt also covers
    /// quitting and reopening Waypoint while the game is still running.
    private func finishExitedWoWLogins() {
        guard wowResultCheck == nil else { return }
        let exited = wowLoginState.attempts.filter { !$0.value.isRunning }
        guard !exited.isEmpty else { return }
        wowResultCheck = Task {
            for (uid, attempt) in exited {
                let rejected = await Task.detached(priority: .utility) {
                    attempt.rejectedToken(options: LaunchOptions(gameKey: "WoW"))
                }.value
                guard wowLoginState.attempts[uid] == attempt else { continue }
                if let rejected, accountList[attempt.owner] != nil {
                    wowLoginState.recovery.reject(rejected, region: attempt.region, needsManualSignIn: !attempt.usedCache)
                    Log.notice(.auth, "wow_sign_in_required", nil, ["uid": uid, "region": attempt.region.rawValue])
                }
                wowLoginState.attempts[uid] = nil
            }
            wowResultCheck = nil
            finishExitedWoWLogins()
        }
    }

    // MARK: WoW accounts

    private func isNativeWoW(_ game: Game) -> Bool {
        game.install.platform == .macOS && GameCatalog.family(for: game.install.productCode) == .worldOfWarcraft
    }

    func canRefreshWoWAccounts(_ game: Game) -> Bool {
        guard isNativeWoW(game), let owner = activeAccount?.id,
              let plan = try? GameLauncher.plan(for: game, region: regionOverride) else { return false }
        return WoWAccountDiscovery.supports(plan.region) && tokenVault.hasToken(account: owner, codename: "WoW")
    }

    func offersWoWAccounts(_ game: Game) -> Bool {
        activeAccount != nil && isNativeWoW(game) && (canRefreshWoWAccounts(game) || !knownWoWAccounts(for: game).isEmpty)
    }

    /// Captured when a menu is built, so its actions apply to the account
    /// and region it showed.
    func wowAccountScope(for game: Game) -> WoWAccountScope? {
        guard isNativeWoW(game), let owner = activeAccount?.id,
              let plan = try? GameLauncher.plan(for: game, region: regionOverride) else { return nil }
        return WoWAccountScope(owner: owner, uid: game.id, region: plan.region)
    }

    func selectedWoWAccount(for game: Game) -> WoWGameAccount? {
        guard let scope = wowAccountScope(for: game) else { return nil }
        return wowAccountStore.selected(owner: scope.owner, uid: scope.uid, region: scope.region)
    }

    /// The last lookup's licenses, plus the saved choice if that lookup no
    /// longer listed it (shown as unavailable).
    func knownWoWAccounts(for game: Game) -> [WoWGameAccount] {
        guard let scope = wowAccountScope(for: game) else { return [] }
        var accounts = wowAccountStore.cachedAccounts(owner: scope.owner, region: scope.region)
        if let selected = selectedWoWAccount(for: game), !accounts.contains(where: { $0.id == selected.id }) { accounts.append(selected) }
        return accounts
    }

    func isAvailableWoWAccount(_ account: WoWGameAccount, for game: Game) -> Bool {
        guard let scope = wowAccountScope(for: game) else { return false }
        return wowAccountStore.isAvailable(account, owner: scope.owner, region: scope.region)
    }

    /// The license the library row shows, when there's a choice to show.
    func shownWoWAccount(for game: Game) -> WoWGameAccount? {
        wowAccountScope(for: game).flatMap { wowAccountStore.shownChoice(in: $0) }
    }

    /// `nil` lets WoW choose at login. Refused while the game is busy, and
    /// when the account or region changed since `scope` was captured.
    func useWoWAccount(_ account: WoWGameAccount?, for game: Game, in scope: WoWAccountScope) throws {
        guard canPlay(game) else { throw Self.wowGameBusy }
        guard wowAccountStore.select(account, in: scope, current: wowAccountScope(for: game)) else { throw Self.wowScopeChanged }
    }

    /// Looks up the licenses for `scope`. With exactly one, it becomes the
    /// choice; with several, the choice is left to the user.
    func findWoWAccounts(for game: Game, in scope: WoWAccountScope) async throws -> [WoWGameAccount] {
        guard !isRunning(game) else { throw WoWAccountDiscovery.Failure.gameRunning }
        guard canPlay(game) else { throw Self.wowGameBusy }
        guard wowAccountScope(for: game) == scope else { throw Self.wowScopeChanged }
        guard canRefreshWoWAccounts(game), let token = tokenVault.token(account: scope.owner, codename: "WoW"),
              token.accountID == scope.owner else {
            throw NSError(domain: "Waypoint", code: 1, userInfo: [NSLocalizedDescriptionKey: "Play WoW once to sign in, then try again."])
        }
        isFindingWoWAccounts = true
        defer { isFindingWoWAccounts = false }
        guard let app = game.appURL, let version = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = version.split(separator: ".").last.flatMap({ UInt64($0) }), build > 0 else {
            throw NSError(domain: "Waypoint", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn’t read this WoW installation’s version."])
        }
        let accounts = try await WoWAccountDiscovery().discover(token: token, build: build, region: scope.region)
        try Task.checkCancellation()
        guard accountList[scope.owner] != nil else { throw CancellationError() }
        guard wowAccountStore.cache(accounts, owner: scope.owner, region: scope.region) else {
            throw NSError(domain: "Waypoint", code: 3, userInfo: [NSLocalizedDescriptionKey: "Couldn’t read Blizzard’s account list."])
        }
        wowAccountStore.selectOnlyAccount(in: scope)
        return wowAccountStore.cachedAccounts(owner: scope.owner, region: scope.region)
    }

    static let wowGameBusy = NSError(domain: "Waypoint", code: 4, userInfo: [
        NSLocalizedDescriptionKey: "Wait for the game to finish, then try again.",
    ])
    /// Retrying can't help: the sheet or menu shows another account's or
    /// region's choices.
    static let wowScopeChanged = NSError(domain: "Waypoint", code: 5, userInfo: [
        NSLocalizedDescriptionKey: "Your account or region changed. Open the menu again to choose.",
    ])

    // MARK: Accounts

    var hasSavedLogin: Bool { activeAccount.map { autoLoginStates[$0.id] != nil } ?? false }

    var savedLoginStatus: String {
        guard let account = activeAccount else { return "Sign in to save a Battle.net login." }
        guard let state = autoLoginStates[account.id] else { return "Automatic login is off. Save a login to enable it." }
        if state.isPaused {
            return "Automatic login is paused. Update the saved login to enable it again."
        }
        if let retry = state.retryAfter, retry > Date() {
            return "Automatic login will be available after \(retry.formatted(date: .omitted, time: .shortened))."
        }
        return "Login saved in Keychain. Automatic login is on."
    }

    func editSavedLogin() {
        guard !isSigningIn, let account = activeAccount else { return }
        isManagingSavedLogin = true
        defer { isManagingSavedLogin = false }
        do {
            let old = try? credentialVault.credentials(account: account.id, allowInteraction: true)
            guard let credentials = CredentialEditor.run(account: account, username: old?.username,
                                                          replacing: hasSavedLogin) else { return }
            try credentialVault.save(credentials, account: account.id)
            autoLoginStates[account.id] = AutoLoginState()
            Log.notice(.auth, "saved_login_updated")
        } catch {
            NSAlert(error: error).runModalInFront()
        }
    }

    func removeSavedLogin() {
        guard !isSigningIn, let account = activeAccount else { return }
        do {
            try credentialVault.remove(account: account.id)
            autoLoginStates.removeValue(forKey: account.id)
            Log.notice(.auth, "saved_login_removed")
        } catch {
            NSAlert(error: error).runModalInFront()
        }
    }

    /// Makes another saved account the one games launch with. Nothing is
    /// fetched: its own web session and tokens are already here.
    func switchAccount(to id: String) {
        guard !isSigningIn, id != accountList.activeID else { return }
        accountList.activate(id)
        Log.notice(.auth, "account_switched", nil, ["accounts": accounts.count])
    }

    /// Signs in to another account in the login window, in a web session of
    /// its own. It becomes the active account.
    func addAccount() async {
        await signIn(title: "Add a Battle.net Account", reason: "add_account")
    }

    /// Signs the active account in again, for when a game won't take its
    /// token. A changed password or authenticator voids all of an account's
    /// tokens, so the other games' ones go too and each gets a fresh one on
    /// its next launch.
    func signInAgain() async {
        guard let account = activeAccount else { return }
        await signIn(title: "Sign In to \(account.displayName) Again", reason: "sign_in_again", replacing: account.id,
                     accountName: account.email)
    }

    /// `replacing`: the account whose saved tokens a sign-in to it replaces;
    /// `accountName`: its email or phone, filled in for the user.
    private func signIn(title: String, reason: String, replacing: String? = nil, accountName: String? = nil) async {
        guard !isSigningIn else { return }
        isAddingAccount = true
        defer { isAddingAccount = false }
        let target = loginTarget()
        let session = WebSessionID.fresh()
        Log.notice(.auth, "login_window_shown", nil, ["codename": target.codename, "region": target.region.rawValue, "reason": reason])
        guard let token = await loginWindow.run(BattleNetLogin.url(codename: target.codename, region: target.region),
                                                title: title, session: session, accountName: accountName,
                                                expectedOwner: replacing)
        else {
            Log.notice(.auth, "sign_in_cancelled", nil, ["reason": reason])
            await WebSession.delete(session)
            return
        }
        Log.info(.auth, "token", nil, ["source": "login_window", "codename": target.codename])
        let saved = await adoptFromLoginWindow(token, codename: target.codename, session: session)
        if saved, target.codename == "WoW" { wowLoginState.reauthenticated(token, region: target.region) }
        if let replacing, token.accountID == replacing {
            if saved {
                do {
                    try tokenVault.removeAll(account: replacing, except: target.codename)
                    Log.notice(.auth, "other_game_tokens_removed")
                } catch {
                    Log.warning(.auth, "token_remove_failed", nil, ["error": error])
                }
            } else {
                // Better asked again on the next Play than handed a dead token.
                tokenVault.removeAll(account: replacing)
                Log.notice(.auth, "all_tokens_removed")
            }
        }
    }

    /// Signs the active account out: its web session and saved tokens are
    /// deleted, and the next saved account, if any, becomes active.
    func signOut() async {
        guard !isSigningIn, let account = activeAccount else { return }
        // If deletion fails, keep the account and report it rather than
        // silently leaving a password behind after Sign Out.
        do { try credentialVault.remove(account: account.id) } catch {
            NSAlert(error: error).runModalInFront()
            return
        }
        autoLoginStates.removeValue(forKey: account.id)
        wowAccountStore.remove(owner: account.id)
        cancelWoWLogCaptures(owner: account.id)
        wowLoginState.remove(owner: account.id)
        hearthstoneLoginRecovery.remove(owner: account.id)
        accountList.remove(account.id)
        tokenVault.removeAll(account: account.id)
        for codename in Set(InstallableProduct.all.map(\.codename)) {
            let options = LaunchOptions(gameKey: codename)
            if let stored = try? options.storedToken(), LoginToken(stored)?.accountID == account.id {
                options.clearToken()
            }
        }
        await WebSession.delete(account.session)
        Log.notice(.auth, "signed_out", nil, ["accounts": accounts.count])
    }

    /// At launch: deletes web sessions no account uses (a cancelled sign-in
    /// leaves one behind), looks up names still missing, and the first time,
    /// finds out who is signed in to the session from before Waypoint had
    /// accounts.
    private func setUpAccounts() async {
        for account in accounts where account.battleTag == nil {
            guard !backgroundWorkSuspended else { needsAccountSetup = true; return }
            await refreshProfile(account.id)
        }
        guard !backgroundWorkSuspended else { needsAccountSetup = true; return }
        let adoptedKey = "adoptedSharedWebSession"
        guard accounts.isEmpty, !UserDefaults.standard.bool(forKey: adoptedKey) else { return }
        UserDefaults.standard.set(true, forKey: adoptedKey)
        guard await WebSession.hasCookies(.shared) else { return }
        let target = loginTarget()
        let result = await SilentTokenFetcher().fetch(BattleNetLogin.url(codename: target.codename, region: target.region),
                                                      session: .shared)
        // Someone may have signed in meanwhile.
        guard case .token(let token) = result, accounts.isEmpty else { return }
        Log.info(.auth, "token", nil, ["source": "web_session", "codename": target.codename, "reason": "adopt"])
        await adopt(token, codename: target.codename, session: .shared)
    }

    /// The game launched last: signing in to an account gets the token for
    /// it, since each game needs one of its own.
    private static let lastPlayedKey = "lastPlayedGame"
    private static let recentlyPlayedKey = "recentlyPlayedGames"

    /// `games`, the most recently played first, then the rest as they were.
    func recentlyPlayedFirst(_ games: [Game]) -> [Game] {
        LibraryOrder.sorted(games, by: recentlyPlayed, id: \.install.uid)
    }

    private func notePlayed(_ started: Set<String>) {
        guard !started.isEmpty else { return }
        // Several at once (Waypoint opened with games running): keep their
        // order among themselves.
        let ids = recentlyPlayed.filter(started.contains) + started.filter { !recentlyPlayed.contains($0) }.sorted()
        recentlyPlayed = Array((ids + recentlyPlayed.filter { !started.contains($0) }).prefix(50))
        UserDefaults.standard.set(recentlyPlayed, forKey: Self.recentlyPlayedKey)
    }

    /// The login page asks which game it signs in to (`app=`): the game
    /// launched last, else the first that can be played, else Hearthstone,
    /// which every account has.
    private func loginTarget() -> (codename: String, region: Region) {
        let last = UserDefaults.standard.string(forKey: Self.lastPlayedKey)
        let candidates = games.filter { $0.id == last } + games.filter { $0.id != last }
        let plan = candidates.lazy.compactMap {
            try? GameLauncher.plan(for: $0, region: self.regionOverride,
                                   windowsEngine: self.windowsEngine(for: $0) ?? .wine)
        }.first
        return (plan?.codename ?? InstallableProduct.hearthstone.codename, plan?.region ?? regionOverride ?? .us)
    }

    /// `adopt` for a token from the login window. One its browser sign-in
    /// returned leaves a saved account's web session as it is, since that
    /// session never signed in, and names the account by what the game
    /// service said.
    @discardableResult
    private func adoptFromLoginWindow(_ token: LoginToken, codename: String, session: WebSessionID,
                                      activate: Bool = true) async -> Bool {
        guard let profile = loginWindow.verifiedProfile, profile.accountID == token.accountID else {
            return await adopt(token, codename: codename, session: session, typedName: loginWindow.typedAccountName,
                               activate: activate)
        }
        Log.info(.auth, "browser_return_adopted", nil, ["codename": codename])
        let kept = accountList[token.accountID]?.session
        if let kept, kept != session { await WebSession.delete(session) }
        return await adopt(token, codename: codename, session: kept ?? session, activate: activate, profile: profile)
    }

    /// Remembers who signed in where: that account, new or saved, becomes
    /// active and keeps the token for next time. A session it no longer uses
    /// is deleted.
    /// `typedName`: the email or phone typed into the login form, which names
    /// the account until (and unless) Blizzard's account page tells the
    /// BattleTag and email.
    /// Returns whether the token made it into the keychain.
    @discardableResult
    private func adopt(_ token: LoginToken, codename: String, session: WebSessionID, typedName: String? = nil,
                       activate: Bool = true, profile: NativeAccountProfile? = nil) async -> Bool {
        let id = token.accountID
        let isNew = accountList[id] == nil
        let unused = accountList.signedIn(id, session: session, activate: activate)
        if let typedName, accountList[id]?.email == nil { accountList.setProfile(id, battleTag: nil, email: typedName) }
        if let profile { accountList.setNativeProfile(profile, for: id) }
        var saved = true
        do {
            try tokenVault.save(token, codename: codename)
            if codename == "WoW" {
                cancelWoWLogCaptures(owner: id)
                wowLoginState.savedReplacement(token)
            }
        } catch {
            saved = false
            Log.warning(.auth, "token_save_failed", nil, ["error": error])
        }
        if isNew { Log.notice(.auth, "account_added", nil, ["accounts": accounts.count]) }
        if let unused { await WebSession.delete(unused) }
        if accountList[id]?.battleTag == nil { Task { await refreshProfile(id) } }
        return saved
    }

    /// Looks up the account's BattleTag and email on Blizzard's account page.
    private func refreshProfile(_ id: String) async {
        guard let account = accountList[id], profileFetches.insert(id).inserted else { return }
        defer { profileFetches.remove(id) }
        switch await ProfileFetcher().fetch(session: account.session) {
        case .signedIn(let profile):
            if let other = profile.accountID, other != id {
                Log.warning(.auth, "profile_other_account")
                return
            }
            accountList.setProfile(id, battleTag: profile.battleTag, email: profile.email)
            Log.info(.auth, "profile", nil, ["battletag": profile.battleTag != nil, "email": profile.email != nil])
        case .signedOut:
            Log.info(.auth, "profile_signed_out")
        case .failed:
            Log.info(.auth, "profile_failed")
        }
    }

    private struct LaunchSignIn {
        var token: LoginToken
        var saved: Bool
    }

    /// Gets a token when Play can't use a saved one. A forced sign-in uses a
    /// fresh web session and skips the WoW ticket exchange.
    private func signInForLaunch(_ plan: LaunchPlan, game: Game, account: Account?, activate: Bool,
                                 forceSignIn: Bool, requireSameAccount: Bool, interactive: Bool = false) async -> LaunchSignIn? {
        let gameName = game.displayName
        // Only where the token came from is logged, never the token.
        let url = BattleNetLogin.url(codename: plan.codename, region: plan.region)
        let title = "Sign in to play \(gameName)" + (activate ? "" : account.map { " as \($0.displayName)" } ?? "")
        // Hearthstone and Diablo IV can get their ticket from the saved WoW
        // login instead of a sign-in of their own. Whatever stops that, the
        // usual sign-in below follows, without a word about it. Not while WoW
        // accounts are being found: that's a game-service sign-in already.
        // At most 5 s for the build and 5 s for the sign-in, as Play waits.
        // The ticket isn't kept: how long it lasts is unknown, and a dead one
        // in the keychain would fail every later Play. A fresh one is cheap.
        if !forceSignIn, !isFindingWoWAccounts, let account, let game = SharedSignIn(codename: plan.codename),
           let issued = await WoWAccountDiscovery(timeout: .seconds(5))
               .sharedTicket(for: game, from: tokenVault.token(account: account.id, codename: "WoW"),
                             account: account.id, region: plan.region),
           accountList[account.id] != nil {
            Log.info(.auth, "token", nil, ["source": "shared_sign_in", "codename": plan.codename])
            return LaunchSignIn(token: issued, saved: false)
        }
        // Cancelled meanwhile: nobody is waiting for a login window.
        guard !Task.isCancelled else { return nil }

        if !interactive, let account, var state = autoLoginStates[account.id], state.begin() {
            autoLoginStates[account.id] = state // Persist before reading/submitting the password.
            let session = forceSignIn ? WebSessionID.fresh() : account.session
            let result: CredentialTokenFetcher.Result
            do {
                if let credentials = try credentialVault.credentials(account: account.id) {
                    Log.info(.auth, "automatic_login_started")
                    result = await CredentialTokenFetcher().fetch(url, session: session, credentials: credentials)
                } else {
                    state.requiresSignIn()
                    result = .failed
                }
            } catch {
                // A locked/unavailable Keychain counts as a temporary failure.
                result = .failed
            }
            switch result {
            case .token(let token):
                guard token.accountID == account.id else {
                    state.requiresSignIn()
                    autoLoginStates[account.id] = state
                    if session != account.session { await WebSession.delete(session) }
                    showWrongSavedAccount(account, asSheet: requireSameAccount, game: game)
                    return nil
                }
                state.succeeded()
                autoLoginStates[account.id] = state
                Log.info(.auth, "token", nil, ["source": "saved_login", "codename": plan.codename])
                let saved = await adopt(token, codename: plan.codename, session: session, activate: activate)
                return LaunchSignIn(token: token, saved: saved)
            case .interaction(let view):
                state.requiresSignIn()
                autoLoginStates[account.id] = state
                Log.notice(.auth, "automatic_login_paused")
                let notice = "Automatic login is paused. Complete sign-in below. If your password changed, \(updateSavedLoginHint(account))."
                guard let token = await loginWindow.run(url, title: title, session: session,
                                                       preparedWebView: view, notice: notice,
                                                       expectedOwner: account.id) else {
                    if session != account.session { await WebSession.delete(session) }
                    return nil
                }
                guard token.accountID == account.id else {
                    if session != account.session { await WebSession.delete(session) }
                    showWrongSavedAccount(account, asSheet: requireSameAccount, game: game)
                    return nil
                }
                // Manual sign-in may have used another password: only an
                // explicit Update Saved Login re-enables these credentials.
                let saved = await adoptFromLoginWindow(token, codename: plan.codename, session: session, activate: activate)
                return LaunchSignIn(token: token, saved: saved)
            case .failed:
                state.failedTemporarily()
                autoLoginStates[account.id] = state
                if session != account.session { await WebSession.delete(session) }
                Log.notice(.auth, "automatic_login_failed", nil, ["attempts": state.attempts, "paused": state.isPaused])
            }
        }

        var notices: [String] = []
        if let account, autoLoginStates[account.id]?.isPaused == true {
            notices.append("Automatic login is paused. Sign in here, then \(updateSavedLoginHint(account)) to replace the saved password.")
        }
        // Signed in, yet asked again: Battle.net's tokens are per game.
        if account != nil, !forceSignIn {
            notices.append("Battle.net signs in to each game separately, so \(gameName) needs its own sign-in. It’s needed only once.")
        }
        let session = WebSessionID.fresh()
        Log.notice(.auth, "login_window_shown", nil, ["codename": plan.codename, "region": plan.region.rawValue, "forced": forceSignIn])
        // Play As and Sign In Again and Play are for one account; a browser
        // sign-in to another is refused there.
        guard let token = await loginWindow.run(url, title: title, session: session, accountName: account?.email,
                                               notice: notices.isEmpty ? nil : notices.joined(separator: "\n\n"),
                                               expectedOwner: forceSignIn || !activate ? account?.id : nil) else {
            await WebSession.delete(session)
            return nil
        }
        // A recovery or Play As must launch the requested account even if the
        // embedded form returns a token for someone else.
        if (!activate || requireSameAccount), let account, token.accountID != account.id {
            await WebSession.delete(session)
            Log.warning(.auth, "play_as_other_account")
            let alert = NSAlert()
            alert.messageText = "That’s a different account"
            alert.informativeText = "You signed in to a different Battle.net account than \(account.displayName), so \(gameName) wasn’t started. Try again and sign in as \(account.displayName)."
            presentWrongAccountAlert(alert, asSheet: requireSameAccount, game: game)
            return nil
        }
        Log.info(.auth, "token", nil, ["source": "login_window", "codename": plan.codename])
        let saved = await adoptFromLoginWindow(token, codename: plan.codename, session: session, activate: activate)
        return LaunchSignIn(token: token, saved: saved)
    }

    /// Where to fix an account's saved login: the menus act on the active one.
    private func updateSavedLoginHint(_ account: Account) -> String {
        account.id == activeAccount?.id
            ? "use Update Saved Login in the account menu or Settings"
            : "switch to \(account.displayName), then use Update Saved Login in the account menu or Settings"
    }

    private func showWrongSavedAccount(_ account: Account, asSheet: Bool, game: Game) {
        Log.warning(.auth, "saved_login_other_account")
        let alert = NSAlert()
        alert.messageText = "The saved login belongs to a different account"
        alert.informativeText = "Automatic login is paused. To enter this account’s login and password, \(updateSavedLoginHint(account))."
        presentWrongAccountAlert(alert, asSheet: asSheet, game: game)
    }

    private func presentWrongAccountAlert(_ alert: NSAlert, asSheet: Bool, game: Game) {
        if asSheet, NSApp.isActive {
            if let window = NSApp.mainWindow {
                alert.beginSheetModal(for: window)
            } else {
                phases[game.id] = .failed(alert.informativeText)
            }
        } else {
            // Also a Play from the Dock or menu bar: no window in front.
            alert.runModalInFront()
        }
    }

    /// Which games are running, by their processes: a Mac game's run its
    /// app's executable, a Windows game's are found by `WineProcesses`.
    /// `processes`: the list from `RunningProcesses.executables()` to go by;
    /// nil reads it now.
    private func refreshRunning(processes: [(pid: pid_t, path: String)]? = nil) {
        finishExitedWoWLogins()
        runningShown += 1
        // One read of the process list serves every game. Launch Services
        // knows the running apps too, but telling where each one is costs a
        // round trip per app, on every return to Waypoint.
        let processes = processes ?? RunningProcesses.executables()
        if let failure = hearthstoneSignInFailure, !processes.contains(where: { $0.pid == failure.pid }) {
            hearthstoneSignInFailure = nil
        }
        let windowsGames = discoveredGames.filter {
            $0.install.platform == .windows && WindowsTitle.forInstall($0.install)?.isEnabled == true
        }
        var windowsProcesses: [String: [Int32]] = [:]
        for game in windowsGames {
            guard let title = WindowsTitle.forInstall(game.install) else { continue }
            windowsProcesses[game.id] = WineProcesses.gameAndLaunchers(
                in: URL(fileURLWithPath: game.install.installPath), title: title, processes: processes)
        }
        var nowRunning = Set(windowsSessions.keys)
        var directories: Set<String> = []
        var nativePIDs: Set<pid_t> = []
        var allPathsKnown = true
        for game in discoveredGames {
            if game.install.platform == .windows {
                if windowsProcesses[game.id]?.isEmpty == false { nowRunning.insert(game.id) }
                allPathsKnown = false
                continue
            }
            guard let app = game.appURL, let path = RunningProcesses.kernelPath(of: app) else {
                allPathsKnown = false
                continue
            }
            directories.insert(path + "/Contents/MacOS")
            let matches = RunningProcesses.gamePIDs(bundlePath: path, in: processes)
            if !matches.isEmpty { nowRunning.insert(game.id) }
            nativePIDs.formUnion(matches)
        }
        nativeGameDirectories = allPathsKnown ? directories : []
        observeNativeExits(nativePIDs)
        let started = nowRunning.subtracting(running)
        notePlayed(Set(discoveredGames.filter { started.contains($0.id) }.map(\.install.uid)))
        running = nowRunning
        for game in windowsGames {
            for pid in windowsProcesses[game.id] ?? [] { observeWindowsExit(pid: pid, game: game) }
        }
        scheduleAutomaticUpdates()
    }

    private func observeNativeExits(_ pids: Set<pid_t>) {
        for pid in Set(nativeExitObservers.keys).subtracting(pids) {
            nativeExitObservers.removeValue(forKey: pid)?.cancel()
        }
        for pid in pids where nativeExitObservers[pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.refreshRunning() }
            }
            nativeExitObservers[pid] = source
            source.activate()
        }
    }

    private func observeWindowsExit(pid: Int32, game: Game) {
        guard windowsObservers[pid] == nil else { return }
        let detectedEngine = WineProcesses.engine(for: pid)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.windowsObservers.removeValue(forKey: pid)?.cancel()
                if let session = self.windowsSessions[game.id] {
                    Task {
                        let survivors = await session.gameExited()
                        if survivors.isEmpty {
                            if self.windowsSessions[game.id] === session { self.windowsSessions.removeValue(forKey: game.id) }
                        } else {
                            for survivor in survivors { self.observeWindowsExit(pid: survivor, game: game) }
                        }
                        self.refreshRunning()
                    }
                } else {
                    Task { await WindowsRuntime.cleanupAfterExit(install: game.install, engine: detectedEngine) }
                }
                self.refreshRunning()
            }
        }
        windowsObservers[pid] = source
        source.activate()
    }

    /// A loose Wine executable has no app bundle for Launch Services to
    /// activate. Reveal the GUI after this Play action while Waypoint still
    /// owns focus; switching to another app cancels the request.
    private func revealWindowsGame(_ game: Game) async {
        guard let title = WindowsTitle.forInstall(game.install), title.isEnabled else { return }
        let root = URL(fileURLWithPath: game.install.installPath)
        for _ in 0..<120 {
            guard windowsSessions[game.id] != nil, NSApp.isActive, !Task.isCancelled else { return }
            if let pid = WineProcesses.gameCore(in: root, title: title).first,
               let app = NSRunningApplication(processIdentifier: pid),
               app.isFinishedLaunching, app.activationPolicy == .regular {
                app.activate(options: [.activateAllWindows])
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    private enum WindowsWindowWait: String { case created, exited, stalled }

    private func waitForWindowsWindow(_ game: Game, title: WindowsTitle) async -> WindowsWindowWait {
        let root = URL(fileURLWithPath: game.install.installPath)
        var seenProcess = false
        for attempt in 0..<180 {
            guard !Task.isCancelled else { return .stalled }
            if hasWindowsWindow(game, title: title) { return .created }
            if WineProcesses.gameAndLaunchers(in: root, title: title).isEmpty {
                if seenProcess || attempt >= 30 { return .exited }
            } else { seenProcess = true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return .stalled
    }

    private func hasWindowsWindow(_ game: Game, title: WindowsTitle) -> Bool {
        let pids = Set(WineProcesses.gameCore(in: URL(fileURLWithPath: game.install.installPath), title: title))
        guard !pids.isEmpty else { return false }
        let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard let owner = window[kCGWindowOwnerPID as String] as? Int32, pids.contains(owner),
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double else { return false }
            // Fullscreen Wine windows can be floating or shielding level.
            return width > 1 && height > 1
        }
    }

    private func watchForLateWindowsWindow(_ game: Game, title: WindowsTitle, session: WindowsGameSession) {
        Task { [weak self] in
            while !Task.isCancelled {
                if let self {
                    guard self.windowsSessions[game.id] === session else { return }
                    guard case .failed = self.phases[game.id] else { return }
                    if self.hasWindowsWindow(game, title: title) {
                        self.phases[game.id] = .idle
                        // Now it's play: automatic updates wait.
                        self.scheduleAutomaticUpdates()
                        Log.info(.launch, "window_created_late", nil, ["uid": game.id])
                        return
                    }
                } else { return }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Apple's component has separate terms. Keep consent local and keyed to
    /// the actual license bytes, shared by games that use the same component.
    func hasAcceptedGraphicsLicense(for title: WindowsTitle?, engine: WindowsEngine = .wine) -> Bool {
        guard let title, title.usesAppleGraphics(for: engine) else { return true }
        guard let hash = windowsCapabilities.graphicsLicenseHash else { return false }
        return UserDefaults.standard.string(forKey: "acceptedWindowsGraphicsLicense") == hash
    }

    private func acceptGraphicsLicense(for title: WindowsTitle?, engine: WindowsEngine = .wine,
                                       over window: NSWindow? = nil) async -> Bool {
        guard let title, title.usesAppleGraphics(for: engine) else { return true }
        let key = "acceptedWindowsGraphicsLicense"
        if let cachedHash = windowsCapabilities.graphicsLicenseHash,
           UserDefaults.standard.string(forKey: key) == cachedHash {
            return true
        }
        let resources = windowsCapabilities.graphicsResources
        let loaded: (Data, String)? = await Task.detached(priority: .userInitiated) {
            guard let data = try? WindowsGraphics.licenseData(from: resources ?? WindowsGraphics.resources) else { return nil }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (data, hash)
        }.value
        guard let (data, hash) = loaded,
              let text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil)
        else {
            let alert = NSAlert()
            alert.messageText = "Graphics component unavailable"
            alert.informativeText = "The graphics license could not be verified. Reinstall or update Waypoint before trying again."
            if let window { _ = await alert.beginSheetModal(for: window) }
            else { alert.runModalInFront() }
            return false
        }
        if windowsCapabilities.graphicsLicenseHash != hash {
            windowsCapabilities.graphicsLicenseHash = hash
        }
        if UserDefaults.standard.string(forKey: key) == hash { return true }
        let alert = NSAlert()
        alert.messageText = "Apple graphics components"
        alert.informativeText = "\(title.displayName) uses Apple's D3DMetal graphics component, provided under the license below. Review the terms before continuing."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 250))
        scroll.hasVerticalScroller = true
        let view = NSTextView(frame: scroll.bounds)
        view.isEditable = false
        view.isSelectable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textStorage?.setAttributedString(text)
        scroll.documentView = view
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Agree and Continue")
        alert.addButton(withTitle: "Cancel")
        let response: NSApplication.ModalResponse = if let window {
            await alert.beginSheetModal(for: window)
        } else {
            alert.runModalInFront()
        }
        guard response == .alertFirstButtonReturn else { return false }
        UserDefaults.standard.set(hash, forKey: key)
        return true
    }
}
