import AppKit
import WaypointCore

/// The games, by what each needs next: Play, Update, or a download to pause
/// or resume, each under its own heading and the most recently played
/// first. Shared by the menu bar item and the Dock menu so both say the
/// same thing the same way.
@MainActor
enum GameMenuItems {
    static func add(to menu: NSMenu, model: AppModel) {
        var play: [NSMenuItem] = [], update: [NSMenuItem] = [], downloading: [NSMenuItem] = []
        // Older WoW releases for other servers keep to their own section, as in the library.
        var legacy: [NSMenuItem] = []
        for game in model.recentlyPlayedFirst(model.games) where game.isSupported {
            if let item = downloadItem(uid: game.id, name: game.displayName, phase: model.phase(of: game), model: model) {
                downloading.append(item)
            } else if model.availableUpdate(for: game) != nil, GameUpdate.canUpdate(game.install) {
                let title = model.running.contains(game.id) ? "\(game.displayName) (running)" : game.displayName
                update.append(ActionItem(title, enabled: model.canUpdate(game)) { [model] in
                    Task { await model.update(game) }
                })
            } else {
                let title = model.running.contains(game.id) ? "\(game.displayName) (running)" : game.displayName
                let item = ActionItem(title, enabled: model.canPlay(game)) { [model] in
                    // A Windows game has no app for macOS to bring forward:
                    // Waypoint does it, and only while it's the active app,
                    // which a Dock or menu bar click doesn't make it.
                    if game.install.platform == .windows { NSApp.bringToFront() }
                    Task { await model.play(game) }
                }
                if game.install.isLegacyClient { legacy.append(item) } else { play.append(item) }
            }
        }
        for product in model.installable {
            if let item = downloadItem(uid: model.installKey(for: product), name: product.displayName,
                                       phase: model.phase(of: product), model: model) {
                downloading.append(item)
            }
        }
        addSection("Play", play, to: menu)
        addSection("Older World of Warcraft", legacy, to: menu)
        addSection("Update", update, to: menu)
        addSection("Downloads", downloading, to: menu)
    }

    private static func addSection(_ title: String, _ items: [NSMenuItem], to menu: NSMenu) {
        guard !items.isEmpty else { return }
        // A dimmed item rather than a section header: the Dock draws its
        // menu itself, and only recent versions draw those.
        let header = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        items.forEach(menu.addItem)
    }

    private static func downloadItem(uid: String, name: String, phase: AppModel.Phase, model: AppModel) -> NSMenuItem? {
        switch phase {
        case .updating:
            return ActionItem("Pause \(name)", enabled: model.canPauseDownload(uid: uid)) { [model] in
                model.pauseDownload(uid: uid)
            }
        case .pausing:
            return ActionItem("Pausing \(name)…", enabled: false) {}
        case .failed where !model.canResumeDownload(uid: uid):
            return nil
        case .paused where model.isWaitingForSchedule(uid: uid):
            // The row's Update Now, by the same name.
            return ActionItem("Update \(name) Now", enabled: model.canResumeDownload(uid: uid)) { [model] in
                Task { await model.updateNow(uid: uid) }
            }
        case .paused, .failed:
            return ActionItem("Resume \(name)", enabled: model.canResumeDownload(uid: uid)) { [model] in
                Task { await model.resumeDownload(uid: uid) }
            }
        default: return nil
        }
    }
}
