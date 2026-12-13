import Foundation

/// A manually located original Windows World of Warcraft client. Its identity
/// is local to Waypoint, so Battle.net install and update records cannot claim it.
/// Each supported edition is one exact Windows build with its own measured profile.
public enum LegacyClient {
    public enum Edition: String, CaseIterable, Sendable {
        case vanilla, burningCrusade, wrath, cataclysm, mists

        /// Persisted in located-game records. Wrath's code predates the others: keep it.
        public var productCode: String {
            switch self {
            case .vanilla: "waypoint-vanilla-5875"
            case .burningCrusade: "waypoint-tbc-8606"
            case .wrath: "waypoint-wrath-12340"
            case .cataclysm: "waypoint-cata-15595"
            case .mists: "waypoint-mists-18414"
            }
        }

        public var displayName: String {
            switch self {
            case .vanilla: "World of Warcraft 1.12"
            case .burningCrusade: "World of Warcraft: The Burning Crusade"
            case .wrath: "World of Warcraft: Wrath of the Lich King"
            case .cataclysm: "World of Warcraft: Cataclysm"
            case .mists: "World of Warcraft: Mists of Pandaria"
            }
        }

        /// The short name in messages about a game that is already identified.
        public var shortName: String {
            switch self {
            case .vanilla: "World of Warcraft 1.12"
            case .burningCrusade: "The Burning Crusade"
            case .wrath: "Wrath of the Lich King"
            case .cataclysm: "Cataclysm"
            case .mists: "Mists of Pandaria"
            }
        }

        /// The patch players know the release by, as the library shows it.
        public var patch: String {
            switch self {
            case .vanilla: "1.12.1"
            case .burningCrusade: "2.4.3"
            case .wrath: "3.3.5a"
            case .cataclysm: "4.3.4"
            case .mists: "5.4.8"
            }
        }

        public var build: Int {
            switch self {
            case .vanilla: 5875
            case .burningCrusade: 8606
            case .wrath: 12340
            case .cataclysm: 15595
            case .mists: 18414
            }
        }

        /// VS_FIXEDFILEINFO dwFileVersionMS/LS of the release's Wow.exe.
        var fileVersion: (major: Int, minor: Int, patch: Int) {
            switch self {
            case .vanilla: (1, 12, 1)
            case .burningCrusade: (2, 4, 3)
            case .wrath: (3, 3, 5)
            case .cataclysm: (4, 3, 4)
            case .mists: (5, 4, 8)
            }
        }

        public var version: String {
            let v = fileVersion
            return "\(v.major).\(v.minor).\(v.patch).\(build)"
        }

        /// Base archives every complete installation of the release has in Data.
        var archives: [String] {
            switch self {
            case .vanilla: ["dbc.MPQ", "terrain.MPQ"]
            case .burningCrusade: ["common.MPQ"]
            case .wrath: ["common.MPQ", "lichking.MPQ"]
            case .cataclysm: ["art.MPQ", "expansion3.MPQ"]
            case .mists: ["misc.MPQ", "expansion4.MPQ"]
            }
        }

        /// Where the release reads its login server from, as measured with each
        /// client: 1.12.1 and 2.4.3 prefer realmlist.wtf in the game folder,
        /// 3.3.5a and 4.3.4 the one in the active Data language folder, each
        /// falling back to Config.wtf. 5.4.8 reads only Config.wtf.
        enum RealmList { case gameFolder, activeLocale, config }

        var realmList: RealmList {
            switch self {
            case .vanilla, .burningCrusade: .gameFolder
            case .wrath, .cataclysm: .activeLocale
            case .mists: .config
            }
        }

        public enum Graphics: String, Sendable { case direct3D9 = "mtld3d", direct3D11 = "dxmt" }

        /// Measured on Mach9 0.4.0: 1.12 to 3.3.5a draw with Direct3D 9 (mtld3d);
        /// 4.3.4 and 5.4.8 with Direct3D 11 (DXMT). 4.3.4 picks Direct3D 9 when
        /// Config.wtf doesn't name an API, which paced frames worse.
        public var graphics: Graphics {
            switch self {
            case .vanilla, .burningCrusade, .wrath: .direct3D9
            case .cataclysm, .mists: .direct3D11
            }
        }

        public init?(productCode: String) {
            guard let edition = Self.allCases.first(where: { $0.productCode == productCode }) else { return nil }
            self = edition
        }

        static func matching(_ version: FileVersion) -> Self? {
            allCases.first { edition in
                let v = edition.fileVersion
                return version.major == v.major && version.minor == v.minor
                    && version.patch == v.patch && version.build == edition.build
            }
        }
    }

    struct FileVersion: Equatable {
        var major, minor, patch, build: Int
        var description: String { "\(major).\(minor).\(patch).\(build)" }
    }

    /// The patch list for messages about unsupported folders.
    public static var supportedPatches: String {
        let patches = Edition.allCases.map(\.patch)
        return patches.dropLast().joined(separator: ", ") + " and " + patches.last!
    }

    public enum LocationError: LocalizedError, Equatable {
        case missingProgram, only64Bit, unsupportedBuild(String), wrongVersion, missingArchive(Edition, String), changed
        /// A folder of clients in which none is supported.
        case noneSupported(String)

        /// The sheet's title: what kind of problem the folder has.
        public var title: String {
            switch self {
            case .missingProgram, .noneSupported: "No supported World of Warcraft version found"
            case .only64Bit: "This copy can’t run in Waypoint"
            case .unsupportedBuild, .wrongVersion: "This version isn’t supported"
            case .missingArchive: "This copy is incomplete"
            case .changed: "This folder changed"
            }
        }

        public var errorDescription: String? {
            switch self {
            case .missingProgram:
                return "Choose the folder that contains Wow.exe and the Data folder, or a folder of such folders."
            case .only64Bit:
                return "This folder only has the 64-bit Wow-64.exe. Waypoint runs the 32-bit Wow.exe that comes with the same release."
            case .unsupportedBuild(let version):
                return "This Wow.exe is version \(version). Waypoint supports the Windows releases \(LegacyClient.supportedPatches)."
            case .wrongVersion:
                return "This Wow.exe isn’t a 32-bit Windows World of Warcraft client. Waypoint supports the Windows releases \(LegacyClient.supportedPatches)."
            case .missingArchive(let edition, _):
                return "This \(edition.shortName) folder is missing game data. Choose a complete installation."
            case .changed:
                return "This folder now holds a different version of World of Warcraft. Waypoint has updated your library."
            case .noneSupported(let folder):
                return "None of the folders in “\(folder)” has a complete copy of a supported version. Waypoint supports the Windows releases \(LegacyClient.supportedPatches)."
            }
        }
    }

    /// Identifies the edition by Wow.exe's exact PE file version and checks that
    /// its base archives are present. Call off the main thread, including before launch.
    public static func identify(in folder: URL) throws -> (edition: Edition, program: URL) {
        guard let program = program(in: folder), isRegularFile(program) else {
            if let wide = program(in: folder, names: ["Wow-64.exe", "WoW-64.exe", "wow-64.exe", "WOW-64.EXE"]),
               isRegularFile(wide) { throw LocationError.only64Bit }
            throw LocationError.missingProgram
        }
        guard let resource = WindowsExecutableResources.read(.i386Version, at: program),
              let version = fileVersion(resource) else { throw LocationError.wrongVersion }
        guard let edition = Edition.matching(version) else { throw LocationError.unsupportedBuild(version.description) }
        let data = folder.appendingPathComponent("Data", isDirectory: true)
        for name in edition.archives {
            let archive = data.appendingPathComponent(name)
            guard isRegularFile(archive), FileManager.default.isReadableFile(atPath: archive.path) else {
                throw LocationError.missingArchive(edition, name)
            }
        }
        return (edition, program)
    }

    /// Checks that the folder still holds `edition`: the user may have replaced the client.
    public static func executable(in folder: URL, edition: Edition) throws -> URL {
        let found = try identify(in: folder)
        guard found.edition == edition else { throw LocationError.changed }
        return found.program
    }

    static func install(in folder: URL) throws -> ProductInstall {
        let edition = try identify(in: folder).edition
        return ProductInstall(uid: edition.productCode, productCode: edition.productCode,
                              installPath: folder.standardizedFileURL.path, version: edition.version, platform: .windows)
    }

    /// The selected client, or the clients in a folder of clients.
    public static func locate(at selection: URL, fileManager fm: FileManager = .default) throws -> [LocatedGames.Location] {
        let selectionError: Error
        do {
            return [try LocatedGames.Location(at: selection, installs: [install(in: selection)])]
        } catch {
            selectionError = error
        }
        let children = (try? fm.contentsOfDirectory(at: selection, includingPropertiesForKeys: [.isDirectoryKey],
                                                    options: [.skipsHiddenFiles, .skipsPackageDescendants])) ?? []
        var found: [LocatedGames.Location] = [], childErrors: [Error] = []
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where child.pathExtension != "app" && (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            do { found.append(try LocatedGames.Location(at: child, installs: [install(in: child)])) }
            catch LocationError.missingProgram { continue }
            catch { childErrors.append(error) }
        }
        if !found.isEmpty { return found }
        // A lone client one level down explains itself better than "no Wow.exe here".
        if case LocationError.missingProgram = selectionError, !childErrors.isEmpty {
            throw childErrors.count == 1 ? childErrors[0] : LocationError.noneSupported(selection.lastPathComponent)
        }
        throw selectionError
    }

    /// Filesystem presence only. Full detection is done during location and
    /// the background scan, and repeated on launch.
    static func program(in folder: URL, fileManager: FileManager = .default,
                        names: [String] = ["Wow.exe", "WoW.exe", "wow.exe", "WOW.EXE"]) -> URL? {
        for name in names {
            let path = folder.appendingPathComponent(name)
            if fileManager.fileExists(atPath: path.path) { return path }
        }
        return nil
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    /// RT_VERSION has a tree of length-prefixed UTF-16 blocks, with values
    /// and children aligned to DWORD boundaries. A localized file description
    /// or the fixed product version may differ from the executable's file version.
    /// Returns the file version of an application whose original name is Wow.exe.
    private static func fileVersion(_ bytes: Data) -> FileVersion? {
        struct Block {
            var key: String
            var type: Int
            var value: Range<Int>
            var end: Int
        }
        func word(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func dword(_ i: Int) -> Int { word(i) | word(i + 2) << 16 }
        func aligned(_ n: Int) -> Int { (n + 3) & ~3 }
        func utf16(_ range: Range<Int>) -> String? {
            String(data: bytes.subdata(in: range), encoding: .utf16LittleEndian)
        }
        func block(at start: Int, limit: Int) -> Block? {
            guard start + 6 <= limit else { return nil }
            let end = start + word(start), type = word(start + 4)
            guard end <= limit, type <= 1 else { return nil }
            var i = start + 6
            while i + 2 <= end && word(i) != 0 { i += 2 }
            guard i + 2 <= end, let key = utf16(start + 6..<i) else { return nil }
            let first = aligned(i + 2), last = first + word(start + 2) * (type == 1 ? 2 : 1)
            guard last <= end else { return nil }
            return Block(key: key, type: type, value: first..<last, end: end)
        }
        func children(of parent: Block) -> [Block] {
            var i = aligned(parent.value.upperBound), result: [Block] = []
            while let child = block(at: i, limit: parent.end) {
                result.append(child)
                i = aligned(child.end)
            }
            return result
        }
        guard let root = block(at: 0, limit: bytes.count), root.key == "VS_VERSION_INFO",
              root.type == 0, root.value.count == 52 else { return nil }
        let fixed = root.value.lowerBound
        guard dword(fixed) == 0xfeef04bd, dword(fixed + 36) == 1,
              let strings = children(of: root).first(where: { $0.key == "StringFileInfo" }) else { return nil }
        let named = children(of: strings).contains { table in
            children(of: table).contains { field in
                guard field.key == "OriginalFilename", field.type == 1, field.value.count >= 2,
                      word(field.value.upperBound - 2) == 0 else { return false }
                return utf16(field.value.dropLast(2))?.caseInsensitiveCompare("Wow.exe") == .orderedSame
            }
        }
        guard named else { return nil }
        let high = dword(fixed + 8), low = dword(fixed + 12)
        return FileVersion(major: high >> 16, minor: high & 0xffff, patch: low >> 16, build: low & 0xffff)
    }
}

public extension ProductInstall {
    var legacyEdition: LegacyClient.Edition? {
        platform == .windows ? LegacyClient.Edition(productCode: productCode) : nil
    }

    var isLegacyClient: Bool { legacyEdition != nil }
}
