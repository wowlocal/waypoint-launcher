import Foundation

/// A manually located original Windows client. Its identity is local to
/// Waypoint, so Battle.net install and update records cannot claim it.
public enum WrathClient {
    public static let productCode = "waypoint-wrath-12340"
    public static let displayName = "World of Warcraft: Wrath of the Lich King"
    public static let version = "3.3.5.12340"

    public enum LocationError: LocalizedError {
        case missingProgram, wrongVersion, missingArchive(String)

        public var errorDescription: String? {
            switch self {
            case .missingProgram: return "Choose the installed Wrath folder containing Wow.exe."
            case .wrongVersion: return "Wow.exe must be the 32-bit Windows World of Warcraft 3.3.5a client (build 12340)."
            case .missingArchive(let name): return "The selected Wrath folder is missing a readable Data/\(name)."
            }
        }
    }

    /// Reads the PE version resource and checks that the base and Wrath
    /// archives are present. Call off the main thread, including before launch.
    public static func executable(in folder: URL) throws -> URL {
        guard let program = program(in: folder), isRegularFile(program) else { throw LocationError.missingProgram }
        guard let resource = WindowsExecutableResources.read(.i386Version, at: program),
              matchesVersion(resource) else { throw LocationError.wrongVersion }
        let data = folder.appendingPathComponent("Data", isDirectory: true)
        for name in ["common.MPQ", "lichking.MPQ"] {
            let archive = data.appendingPathComponent(name)
            guard isRegularFile(archive), FileManager.default.isReadableFile(atPath: archive.path) else {
                throw LocationError.missingArchive(name)
            }
        }
        return program
    }

    static func install(in folder: URL) throws -> ProductInstall {
        _ = try executable(in: folder)
        return ProductInstall(uid: productCode, productCode: productCode, installPath: folder.standardizedFileURL.path,
                              version: version, platform: .windows)
    }

    public static func locate(at folder: URL) throws -> LocatedGames.Location {
        try LocatedGames.Location(at: folder, installs: [install(in: folder)])
    }

    /// Filesystem presence only. Full detection is done during location and
    /// the background scan, and repeated on launch.
    static func program(in folder: URL, fileManager: FileManager = .default) -> URL? {
        for name in ["Wow.exe", "WoW.exe", "wow.exe", "WOW.EXE"] {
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
    private static func matchesVersion(_ bytes: Data) -> Bool {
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
              root.type == 0, root.value.count == 52 else { return false }
        let fixed = root.value.lowerBound
        guard dword(fixed) == 0xfeef04bd, dword(fixed + 8) == 0x00030003,
              dword(fixed + 12) == (5 << 16 | 12340), dword(fixed + 36) == 1,
              let strings = children(of: root).first(where: { $0.key == "StringFileInfo" }) else { return false }
        return children(of: strings).contains { table in
            children(of: table).contains { field in
                guard field.key == "OriginalFilename", field.type == 1, field.value.count >= 2,
                      word(field.value.upperBound - 2) == 0 else { return false }
                return utf16(field.value.dropLast(2))?.caseInsensitiveCompare("Wow.exe") == .orderedSame
            }
        }
    }
}

public extension ProductInstall {
    var isWrathClient: Bool { productCode == WrathClient.productCode && platform == .windows }
}
