import Foundation
import WaypointCore

let args = Array(CommandLine.arguments.dropFirst())
if args.first != "logs" {
    Log.info(.cli, "command", nil, ["args": args.joined(separator: " ")])
}

func fail(_ message: String) -> Never {
    Log.error(.cli, "failed", message)
    Diagnostics.shared.flush()
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

switch args.first {
case "list", nil:
    for game in GameLibrary().games() {
        let archs = game.architectures.map(\.rawValue).sorted().joined(separator: "+")
        let status = game.isSupported ? "ok" : (game.appURL == nil ? "app not found" : (game.runsNatively ? "unsupported" : "x86 only"))
        print("\(game.install.uid.padding(toLength: 18, withPad: " ", startingAt: 0)) \(game.displayName.padding(toLength: 24, withPad: " ", startingAt: 0)) \(game.install.region ?? "-")  \(game.install.version ?? "-")  [\(archs.isEmpty ? "-" : archs)] \(status)")
    }

case "check-tokens":
    // Decrypts what Battle.net last wrote, to prove our cipher matches.
    // Prints only the token's shape, never the token.
    var tokens: [String: String] = [:]
    for key in args.dropFirst().isEmpty ? ["WTCG", "WoW", "W3", "Hero"] : Array(args.dropFirst()) {
        let options = LaunchOptions(gameKey: key)
        do {
            guard let token = try options.storedToken() else { print("\(key): no token"); continue }
            let parsed = LoginToken(token)
            tokens[key] = token
            print("\(key): decrypted, valid shape=\(parsed != nil), \(parsed?.redacted ?? "\(token.count) chars"), region=\(options.storedRegion() ?? "-"), locale=\(options.storedLocale() ?? "-")")
        } catch {
            print("\(key): decrypt failed: \(error)")
        }
    }
    let distinct = Set(tokens.values).count
    print("distinct tokens: \(distinct) of \(tokens.count)")

case "plan":
    // Dry run: shows how a game would be started, touches nothing.
    let planArgs = Array(args.dropFirst())
    let useMach9 = planArgs.contains("--mach9")
    let positional = planArgs.filter { $0 != "--mach9" }
    guard positional.count == 1 else { fail("usage: waypoint-cli plan <uid> [--mach9]") }
    let matches = GameLibrary().games().filter { $0.id == positional[0] || $0.install.uid == positional[0] }
    let game: Game
    if useMach9 {
        guard let windows = matches.first(where: { $0.install.platform == .windows }) else {
            fail(matches.isEmpty ? "no game with uid \(positional[0])"
                 : "Windows edition of \(positional[0]) is not installed")
        }
        game = windows
    } else {
        guard let matched = matches.first else { fail("no game with uid \(positional[0])") }
        game = matched
    }
    do {
        let installedApp = URL(fileURLWithPath: "/Applications/Waypoint.app")
        let capabilities = WindowsRuntimeCapabilities.detect(in: Bundle.main.bundleIdentifier == nil ? installedApp : nil)
        let defaults = UserDefaults(suiteName: "dev.waypoint.launcher") ?? .standard
        let engine: WindowsEngine
        if game.install.platform == .windows {
            guard let title = WindowsTitle.forInstall(game.install) else {
                fail("\(LaunchError.unsupported(game.displayName))")
            }
            if useMach9 {
                engine = .mach9
            } else if let resolved = capabilities.effectiveEngine(for: title, preferences: WindowsEnginePreferences.load(from: defaults)) {
                engine = resolved
            } else {
                fail(title.unavailableReason(for: .wine, windowsResources: capabilities.windowsResources,
                                             bridgeResources: capabilities.bridgeResources,
                                             graphicsResources: capabilities.graphicsResources)
                     ?? "Windows support is unavailable for \(game.displayName) on this Mac")
            }
        } else {
            engine = .wine
        }
        let plan = try GameLauncher.plan(for: game, windowsEngine: engine,
                                         windowsResources: capabilities.windowsResources,
                                         windowsBridge: capabilities.bridgeResources,
                                         windowsGraphics: capabilities.graphicsResources)
        print("executable: \(plan.executable.path)")
        print("arguments:  \(plan.arguments.joined(separator: " "))")
        if plan.isWindows { print("engine:     \(engine.rawValue)") }
        if let app = plan.applicationToOpen { print("application: \(app.path)") }
        else { print("cwd:        \(plan.workingDirectory.path)") }
        print("prefs:      net.battle \"Launch Options/\(plan.codename)/{WEB_TOKEN,REGION=\(plan.region.launchOptionValue)\(plan.locale.map { ",LOCALE=\($0)" } ?? "")}\"")
        print("login:      \(BattleNetLogin.url(codename: plan.codename, region: plan.region))")
    } catch {
        fail("\(error)")
    }

case "check-updates":
    await refreshCatalog()
    await checkUpdates()

case "update":
    await refreshCatalog()
    await update(Array(args.dropFirst()))

case "cleanup":
    await refreshCatalog()
    await cleanup(Array(args.dropFirst()))

case "fetch":
    await fetch(Array(args.dropFirst()))

case "install":
    await refreshCatalog()
    await install(Array(args.dropFirst()))

case "catalog":
    await refreshCatalog(force: args.contains("--refresh"))
    for product in InstallableProduct.available(for: catalogRegion()) {
        print("\(product.uid)  \(product.productCode)  \(product.displayName)  [\(product.supportedPlatforms.map(\.rawValue).sorted().joined(separator: ","))]")
    }

case "logs":
    await logs(Array(args.dropFirst()))

case "launch":
    await launch(Array(args.dropFirst()))

case "repair-install-metadata":
    do { print("Restored \(try BattleNetInstallMetadata.repair()) metadata records") }
    catch { fail("\(error)") }

case "diagnose":
    diagnose()

case "recover-wow-update":
    guard args.count == 2 else { fail("usage: waypoint-cli recover-wow-update <WoW install root>") }
    do {
        try GameLauncher.recoverWoWUpdate(at: URL(fileURLWithPath: args[1], isDirectory: true))
        print("Recovered the interrupted WoW update. Downloaded data is indexed and the installed builds are unchanged.")
    } catch { fail(errorMessage(error)) }
case "storage-check":
    // `storage-check <Data/data> [--repair]`: what the game checks before
    // reading a local storage (issue #19); `--repair` fixes what it can prove.
    let rest = Array(args.dropFirst())
    guard let path = rest.first(where: { !$0.hasPrefix("--") }) else { fail("usage: waypoint-cli storage-check <Data/data> [--repair]") }
    let dir = URL(fileURLWithPath: path)
    do {
        func show(_ r: CASC.StructureReport) {
            for (k, v) in r.logFields.sorted(by: { $0.key < $1.key }) { print("  \(k): \(v)") }
            for e in (r.outOfBounds + r.displaced).prefix(20) {
                print("  entry \(e.key.hex) archive \(e.archive) offset \(e.offset) size \(e.size)")
            }
        }
        if rest.contains("--repair") {
            // Like the app: never while the game or Battle.net may be writing.
            let root = dir.standardizedFileURL.deletingLastPathComponent().deletingLastPathComponent()
            guard RunningProcesses.inside(root).isEmpty else { fail("\(UpdateError.gameRunning)") }
            try BattleNet.ensureNotRunning()
            let repair = try CASC.repairStructure(dir)
            print("before:"); show(repair.before)
            print("rebuilt header slots \(repair.rebuiltHeaderSlots), indexed header slots \(repair.indexedHeaderSlots), dropped entries \(repair.droppedEntries)")
            print("after:"); show(repair.after)
        } else {
            let report = try CASC.inspectStructure(dir, checkOverlaps: true)
            print(report.isDamaged ? "DAMAGED" : (report.isEmpty ? "sound" : "sound (with notes)")); show(report)
        }
    } catch { fail("\(error)") }

default:
    fail("usage: waypoint-cli [list | catalog [--refresh] | plan <uid> [--mach9] | check-tokens [GAMEKEY…] | check-updates | update <uid> [--path root] [--state file] [--verify] [--language xxXX [--speech xxXX]] [--dry-run] | cleanup <uid> [--path root] [--state file] [--dry-run [--without product]] | fetch <uid> <regex> <dir> | install <uid> <dir> [options] | launch <uid> [--state file] [--dry-run] | logs [options] | repair-install-metadata | diagnose | recover-wow-update <WoW install root> | storage-check <Data/data> [--repair]]")
}

Diagnostics.shared.flush()
