import Foundation
import Testing
@testable import WaypointCore

/// Synthetic PE metadata only. The fixture contains no game code or assets.
func makeLegacyFixture(at folder: URL, edition: LegacyClient.Edition = .wrath, build: Int? = nil,
                       minor: Int? = nil, originalName: String = "WoW.exe", program: String = "Wow.exe") throws {
    func put(_ n: Int, at i: Int, in data: inout Data, count: Int = 4) {
        for j in 0..<count { data[i + j] = UInt8(truncatingIfNeeded: n >> (j * 8)) }
    }
    func string(_ s: String) -> Data { (s + "\0").data(using: .utf16LittleEndian)! }
    func align(_ data: inout Data) { while !data.count.isMultiple(of: 4) { data.append(0) } }
    func block(_ key: String, type: Int = 1, value: Data = Data(), children: [Data] = []) -> Data {
        var data = Data(repeating: 0, count: 6)
        put(value.count / (type == 1 ? 2 : 1), at: 2, in: &data, count: 2)
        put(type, at: 4, in: &data, count: 2)
        data.append(string(key)); align(&data)
        data.append(value)
        for child in children { align(&data); data.append(child) }
        put(data.count, at: 0, in: &data, count: 2)
        return data
    }
    var fixed = Data(repeating: 0, count: 52)
    put(0xfeef04bd, at: 0, in: &fixed)
    put(0x00010000, at: 4, in: &fixed)
    let version = edition.fileVersion
    put(version.major << 16 | (minor ?? version.minor), at: 8, in: &fixed)
    put(version.patch << 16 | (build ?? edition.build), at: 12, in: &fixed)
    put(1, at: 36, in: &fixed)
    let filename = block("OriginalFilename", value: string(originalName))
    let strings = block("StringFileInfo", children: [block("040904b0", children: [filename])])
    let resource = block("VS_VERSION_INFO", type: 0, value: fixed, children: [strings])
    var pe = Data(repeating: 0, count: 0x300)
    put(0x5a4d, at: 0, in: &pe); put(0x80, at: 0x3c, in: &pe)
    put(0x4550, at: 0x80, in: &pe)
    put(0x14c, at: 0x84, in: &pe, count: 2)
    put(1, at: 0x86, in: &pe, count: 2)
    put(0xe0, at: 0x94, in: &pe, count: 2)
    put(0x102, at: 0x96, in: &pe, count: 2)
    put(0x10b, at: 0x98, in: &pe, count: 2)
    put(16, at: 0xf4, in: &pe)
    let resourceSize = 0x100 + resource.count
    put(0x1000, at: 0x108, in: &pe); put(resourceSize, at: 0x10c, in: &pe)
    put(0x1000, at: 0x184, in: &pe); put(resourceSize, at: 0x188, in: &pe); put(0x200, at: 0x18c, in: &pe)
    for (offset, id, target) in [(0x200, 16, 0x80000020), (0x220, 1, 0x80000040), (0x240, 1033, 0x60)] {
        put(1, at: offset + 14, in: &pe, count: 2)
        put(id, at: offset + 16, in: &pe)
        put(target, at: offset + 20, in: &pe)
    }
    put(0x1100, at: 0x260, in: &pe); put(resource.count, at: 0x264, in: &pe)
    pe.append(resource)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("Data"), withIntermediateDirectories: true)
    for name in ["Wow.exe", "WoW.exe"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
    try pe.write(to: folder.appendingPathComponent(program))
    for name in edition.archives {
        try Data([1]).write(to: folder.appendingPathComponent("Data/" + name))
    }
}

@Test func wrathLocatesPersistsAndRemovesStandaloneClient() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { try? fm.removeItem(at: folder); defaults.removePersistentDomain(forName: domain) }
    try makeLegacyFixture(at: folder)
    // A prepared client may share its read-only archives with another copy.
    let archive = folder.appendingPathComponent("Data/lichking.MPQ")
    let shared = folder.appendingPathComponent("shared.MPQ")
    try fm.moveItem(at: archive, to: shared)
    try fm.createSymbolicLink(at: archive, withDestinationURL: shared)
    let location = try #require(try LegacyClient.locate(at: folder).first)
    let install = try #require(location.installs.first)
    #expect(install.legacyEdition == .wrath && install.productCode == "waypoint-wrath-12340" && install.version == "3.3.5.12340")
    #expect(InstallableProduct.forProduct(install.productCode) == nil)
    #expect(WindowsTitle.forInstall(install) == nil)
    #expect(LocatedGames.installs(at: folder) == [install])
    let store = LocatedGames.Store(defaults: defaults)
    store.add([location])
    var library = GameLibrary(agentDatabase: folder.appendingPathComponent("absent.db"), searchRoots: [],
                              stateStore: InstallStateStore(file: folder.appendingPathComponent("absent.json")))
    library.located = LocatedGames.scan(store.locations())
    let game = try #require(library.games().first)
    #expect(game.locationID == location.id && game.isInstalled && game.architectures == [.i386])
    #expect(game.displayName == "World of Warcraft: Wrath of the Lich King")
    let addons = folder.appendingPathComponent("Interface/AddOns", isDirectory: true)
    try fm.createDirectory(at: addons, withIntermediateDirectories: true)
    #expect(game.addOnsFolder?.standardizedFileURL == addons.standardizedFileURL)
    #expect(game.finderItem.lastPathComponent.caseInsensitiveCompare("Wow.exe") == .orderedSame)
    library.located = .init(locations: store.locations(), disconnected: [location.id])
    #expect(library.games().first?.isOffline == true)
    store.remove(key: install.key, from: location.id)
    library.located = LocatedGames.scan(store.locations())
    #expect(library.games().isEmpty)
    #expect(fm.fileExists(atPath: folder.appendingPathComponent("Wow.exe").path))
    #expect(!fm.fileExists(atPath: folder.appendingPathComponent(".product.db").path))
    store.add(try LegacyClient.locate(at: folder))
    try makeLegacyFixture(at: folder, build: 12341)
    library.located = LocatedGames.scan(store.locations())
    #expect(library.games().isEmpty, "A remembered location must revalidate a replaced executable")
}

@Test func wrathRejectsWrongBuildIdentityArchitectureAndIncompleteData() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: folder) }
    try makeLegacyFixture(at: folder, build: 12341)
    #expect(throws: LegacyClient.LocationError.self) { try LegacyClient.locate(at: folder) }
    try makeLegacyFixture(at: folder, originalName: "Installer.exe")
    #expect(throws: LegacyClient.LocationError.self) { try LegacyClient.locate(at: folder) }
    try makeLegacyFixture(at: folder)
    let exe = folder.appendingPathComponent("Wow.exe")
    let original = try Data(contentsOf: exe)
    for (offset, value): (Int, UInt8) in [(0x84, 0x64), (0x97, 0x20), (0x98, 0x0c), (0x300, 6)] {
        var mutated = original
        mutated[offset] = value
        try mutated.write(to: exe)
        #expect(throws: LegacyClient.LocationError.self) { try LegacyClient.locate(at: folder) }
    }
    try original.write(to: exe)
    try fm.removeItem(at: folder.appendingPathComponent("Data/lichking.MPQ"))
    #expect(throws: LegacyClient.LocationError.self) { try LegacyClient.locate(at: folder) }
}

@Test func everyEditionIsIdentifiedByItsExactWindowsBuild() throws {
    let fm = FileManager.default
    let expected: [(LegacyClient.Edition, String, String, String)] = [
        (.vanilla, "waypoint-vanilla-5875", "1.12.1.5875", "1.12.1"),
        (.burningCrusade, "waypoint-tbc-8606", "2.4.3.8606", "2.4.3"),
        (.wrath, "waypoint-wrath-12340", "3.3.5.12340", "3.3.5a"),
        (.cataclysm, "waypoint-cata-15595", "4.3.4.15595", "4.3.4"),
        (.mists, "waypoint-mists-18414", "5.4.8.18414", "5.4.8"),
    ]
    #expect(expected.map(\.0) == LegacyClient.Edition.allCases)
    for (edition, code, version, patch) in expected {
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        // 1.12 ships its program as WoW.exe; the others as Wow.exe.
        try makeLegacyFixture(at: folder, edition: edition, program: edition == .vanilla ? "WoW.exe" : "Wow.exe")
        let found = try LegacyClient.identify(in: folder)
        #expect(found.edition == edition)
        let install = try LegacyClient.install(in: folder)
        #expect(install.productCode == code && install.uid == code && install.version == version && install.platform == .windows)
        #expect(install.legacyEdition == edition && edition.patch == patch)
        #expect(LegacyClient.Edition(productCode: code) == edition)
        #expect(InstallableProduct.forProduct(code) == nil && WindowsTitle.forInstall(install) == nil)
        #expect(GameCatalog.displayName(for: install) == edition.displayName)
        #expect(LocatedGames.installs(at: folder) == [install])
        // A neighbouring build of the same release is a different client.
        for build in [edition.build - 1, edition.build + 1] {
            try makeLegacyFixture(at: folder, edition: edition, build: build)
            let v = edition.fileVersion
            #expect(throws: LegacyClient.LocationError.unsupportedBuild("\(v.major).\(v.minor).\(v.patch).\(build)")) {
                try LegacyClient.identify(in: folder)
            }
            #expect(LocatedGames.installs(at: folder).isEmpty)
        }
        try makeLegacyFixture(at: folder, edition: edition, minor: edition.fileVersion.minor + 1)
        #expect(throws: LegacyClient.LocationError.self) { try LegacyClient.identify(in: folder) }
        try makeLegacyFixture(at: folder, edition: edition)
        try fm.removeItem(at: folder.appendingPathComponent("Data/" + edition.archives.last!))
        #expect(throws: LegacyClient.LocationError.missingArchive(edition, edition.archives.last!)) {
            try LegacyClient.identify(in: folder)
        }
    }
    // The 64-bit program of the 4.x and 5.x releases isn't run; say what is missing.
    let wide = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: wide) }
    try makeLegacyFixture(at: wide, edition: .mists, program: "Wow-64.exe")
    #expect(throws: LegacyClient.LocationError.only64Bit) { try LegacyClient.locate(at: wide) }
    try fm.removeItem(at: wide.appendingPathComponent("Wow-64.exe"))
    #expect(throws: LegacyClient.LocationError.missingProgram) { try LegacyClient.locate(at: wide) }
}

@Test func editionsCoexistInOneLibraryAndAFolderOfClientsLocatesEach() throws {
    let fm = FileManager.default
    let parent = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { try? fm.removeItem(at: parent); defaults.removePersistentDomain(forName: domain) }
    let editions: [LegacyClient.Edition] = [.vanilla, .burningCrusade, .wrath, .cataclysm, .mists]
    for edition in editions {
        try makeLegacyFixture(at: parent.appendingPathComponent(edition.patch), edition: edition)
    }
    try fm.createDirectory(at: parent.appendingPathComponent("Screenshots"), withIntermediateDirectories: true)
    let found = try LegacyClient.locate(at: parent)
    #expect(found.flatMap(\.installs).compactMap(\.legacyEdition) == editions)
    // The general Locate Installed Games… finds the same clients in a folder of games.
    #expect(Set(LocatedGames.locate(at: parent).flatMap(\.installs).map(\.key)) == Set(found.flatMap(\.installs).map(\.key)))
    let store = LocatedGames.Store(defaults: defaults)
    store.add(found)
    var library = GameLibrary(agentDatabase: parent.appendingPathComponent("absent.db"), searchRoots: [],
                              stateStore: InstallStateStore(file: parent.appendingPathComponent("absent.json")))
    library.located = LocatedGames.scan(store.locations())
    let games = library.games()
    #expect(Set(games.map(\.id)).count == editions.count)
    #expect(Set(games.map(\.displayName)) == Set(editions.map(\.displayName)))
    #expect(games.allSatisfy { $0.isInstalled && $0.architectures == [.i386] && $0.install.isLegacyClient })

    // Replacing a client with another release changes what its row is, and a
    // launch of the old edition refuses the new program.
    let wrath = parent.appendingPathComponent("3.3.5a")
    try makeLegacyFixture(at: wrath, edition: .cataclysm)
    #expect(throws: LegacyClient.LocationError.changed) { try LegacyClient.executable(in: wrath, edition: .wrath) }
    library.located = LocatedGames.scan(store.locations())
    let editionsNow = library.games().filter { $0.install.installPath == wrath.standardizedFileURL.path }.compactMap(\.install.legacyEdition)
    #expect(editionsNow == [.cataclysm])

    // A folder with one unsupported client explains that client.
    let single = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: single) }
    try makeLegacyFixture(at: single.appendingPathComponent("Client"), edition: .wrath, build: 11723)
    #expect(throws: LegacyClient.LocationError.unsupportedBuild("3.3.5.11723")) { try LegacyClient.locate(at: single) }
    // Several, none usable: the sheet speaks of the folder, not of a missing Wow.exe.
    try makeLegacyFixture(at: single.appendingPathComponent("Other"), edition: .mists, build: 18413)
    #expect(throws: LegacyClient.LocationError.noneSupported(single.lastPathComponent)) { try LegacyClient.locate(at: single) }
}

@Test func unsupportedFolderMessagesNameTheSupportedReleases() {
    #expect(LegacyClient.supportedPatches == "1.12.1, 2.4.3, 3.3.5a, 4.3.4 and 5.4.8")
    let message = LegacyClient.LocationError.unsupportedBuild("3.3.5.11723").errorDescription ?? ""
    #expect(message.contains("3.3.5.11723") && message.contains("5.4.8"))
    #expect(LegacyClient.LocationError.only64Bit.errorDescription?.contains("Wow-64.exe") == true)
    // An incomplete copy names its release, not a file.
    let incomplete = LegacyClient.LocationError.missingArchive(.mists, "misc.MPQ")
    #expect(incomplete.title == "This copy is incomplete")
    #expect(incomplete.errorDescription == "This Mists of Pandaria folder is missing game data. Choose a complete installation.")
}

/// Opt-in check against real clients, which can't ship with the tests:
/// WAYPOINT_LEGACY_CLIENTS=<folder of client folders> swift test --filter realClients
@Test(.enabled(if: ProcessInfo.processInfo.environment["WAYPOINT_LEGACY_CLIENTS"] != nil))
func realClientsAreIdentifiedByTheirExactBuild() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["WAYPOINT_LEGACY_CLIENTS"]!, isDirectory: true)
    let found = try LegacyClient.locate(at: root).flatMap(\.installs)
    for install in found {
        print("real client:", URL(fileURLWithPath: install.installPath).lastPathComponent, install.productCode, install.version ?? "")
    }
    #expect(Set(found.compactMap(\.legacyEdition)) == Set(LegacyClient.Edition.allCases))
}
