import AppKit
import WaypointCore

/// One line per game, with the command that game needs next: Play, Update,
/// or Pause/Resume while it downloads. Shared by the menu bar item and the
/// Dock menu so both say the same thing the same way.
@MainActor
enum GameMenuItems {
    static func add(to menu: NSMenu, model: AppModel) {
        for game in model.games where game.isSupported {
            if let item = downloadItem(uid: game.id, name: game.displayName, phase: model.phase(of: game), model: model) {
                menu.addItem(item)
                addCancelDownload(to: menu, uid: game.id, name: game.displayName, model: model)
            } else if let update = model.availableUpdate(for: game), GameUpdate.canUpdate(game.install) {
                menu.addItem(ActionItem("Update \(game.displayName) to \(update.latest.name)",
                                        enabled: model.canUpdate(game)) { [model] in
                    Task { await model.update(game) }
                })
            } else {
                let title = model.running.contains(game.id) ? "\(game.displayName) (running)" : "Play \(game.displayName)"
                menu.addItem(ActionItem(title, enabled: model.canPlay(game)) { [model] in
                    // A Windows game has no app for macOS to bring forward:
                    // Waypoint does it, and only while it's the active app,
                    // which a Dock or menu bar click doesn't make it.
                    if game.install.platform == .windows { NSApp.bringToFront() }
                    Task { await model.play(game) }
                })
            }
        }
        for product in model.installable {
            let uid = model.installKey(for: product)
            if let item = downloadItem(uid: uid, name: product.displayName, phase: model.phase(of: product), model: model) {
                menu.addItem(item)
                addCancelDownload(to: menu, uid: uid, name: product.displayName, model: model)
            }
        }
    }

    private static func addCancelDownload(to menu: NSMenu, uid: String, name: String, model: AppModel) {
        guard model.canCancelDownload(uid: uid) else { return }
        menu.addItem(ActionItem("Cancel \(name) Download") { [model] in model.cancelDownload(uid: uid) })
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
