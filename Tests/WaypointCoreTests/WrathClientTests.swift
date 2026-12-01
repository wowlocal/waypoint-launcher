import Foundation
import Testing
@testable import WaypointCore

/// Synthetic PE metadata only. The fixture contains no game code or assets.
func makeWrathFixture(at folder: URL, build: Int = 12340, originalName: String = "WoW.exe") throws {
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
    put(0x00030003, at: 8, in: &fixed)
    put(5 << 16 | build, at: 12, in: &fixed)
    put(1, at: 36, in: &fixed)
    let filename = block("OriginalFilename", value: string(originalName))
    let strings = block("StringFileInfo", children: [block("040904b0", children: [filename])])
    let version = block("VS_VERSION_INFO", type: 0, value: fixed, children: [strings])
    var pe = Data(repeating: 0, count: 0x300)
    put(0x5a4d, at: 0, in: &pe); put(0x80, at: 0x3c, in: &pe)
    put(0x4550, at: 0x80, in: &pe)
    put(0x14c, at: 0x84, in: &pe, count: 2)
    put(1, at: 0x86, in: &pe, count: 2)
    put(0xe0, at: 0x94, in: &pe, count: 2)
    put(0x102, at: 0x96, in: &pe, count: 2)
    put(0x10b, at: 0x98, in: &pe, count: 2)
    put(16, at: 0xf4, in: &pe)
    let resourceSize = 0x100 + version.count
    put(0x1000, at: 0x108, in: &pe); put(resourceSize, at: 0x10c, in: &pe)
    put(0x1000, at: 0x184, in: &pe); put(resourceSize, at: 0x188, in: &pe); put(0x200, at: 0x18c, in: &pe)
    for (offset, id, target) in [(0x200, 16, 0x80000020), (0x220, 1, 0x80000040), (0x240, 1033, 0x60)] {
        put(1, at: offset + 14, in: &pe, count: 2)
        put(id, at: offset + 16, in: &pe)
        put(target, at: offset + 20, in: &pe)
    }
    put(0x1100, at: 0x260, in: &pe); put(version.count, at: 0x264, in: &pe)
    pe.append(version)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("Data"), withIntermediateDirectories: true)
    try pe.write(to: folder.appendingPathComponent("Wow.exe"))
    for name in ["common.MPQ", "lichking.MPQ"] {
        try Data([1]).write(to: folder.appendingPathComponent("Data/" + name))
    }
}

@Test func wrathLocatesPersistsAndRemovesStandaloneClient() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let domain = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: domain))
    defer { try? fm.removeItem(at: folder); defaults.removePersistentDomain(forName: domain) }
    try makeWrathFixture(at: folder)
    // A prepared client may share its read-only archives with another copy.
    let archive = folder.appendingPathComponent("Data/lichking.MPQ")
    let shared = folder.appendingPathComponent("shared.MPQ")
    try fm.moveItem(at: archive, to: shared)
    try fm.createSymbolicLink(at: archive, withDestinationURL: shared)
    let location = try WrathClient.locate(at: folder)
    let install = try #require(location.installs.first)
    #expect(install.isWrathClient && install.version == "3.3.5.12340")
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
    #expect(game.displayName == WrathClient.displayName)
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
    store.add([try WrathClient.locate(at: folder)])
    try makeWrathFixture(at: folder, build: 12341)
    library.located = LocatedGames.scan(store.locations())
    #expect(library.games().isEmpty, "A remembered location must revalidate a replaced executable")
}

@Test func wrathRejectsWrongBuildIdentityArchitectureAndIncompleteData() throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: folder) }
    try makeWrathFixture(at: folder, build: 12341)
    #expect(throws: WrathClient.LocationError.self) { try WrathClient.locate(at: folder) }
    try makeWrathFixture(at: folder, originalName: "Installer.exe")
    #expect(throws: WrathClient.LocationError.self) { try WrathClient.locate(at: folder) }
    try makeWrathFixture(at: folder)
    let exe = folder.appendingPathComponent("Wow.exe")
    let original = try Data(contentsOf: exe)
    for (offset, value): (Int, UInt8) in [(0x84, 0x64), (0x97, 0x20), (0x98, 0x0c), (0x300, 6)] {
        var mutated = original
        mutated[offset] = value
        try mutated.write(to: exe)
        #expect(throws: WrathClient.LocationError.self) { try WrathClient.locate(at: folder) }
    }
    try original.write(to: exe)
    try fm.removeItem(at: folder.appendingPathComponent("Data/lichking.MPQ"))
    #expect(throws: WrathClient.LocationError.self) { try WrathClient.locate(at: folder) }
}
