import Darwin
import Foundation

/// A snapshot for the located legacy Windows client's Server Settings sheet.
public struct LegacyServerSettings: Sendable {
    public let address: String
    /// The active Data language folder, for releases that keep the realm list there.
    public let locale: String?
    private let directory: URL
    private let file: URL
    private let contents: Data?

    public static func load(from gameDirectory: URL) throws -> Self {
        // URL's symlink resolution can shorten /private/var back to /var on macOS.
        guard let resolved = realpath(gameDirectory.path, nil) else { throw posixError() }
        defer { free(resolved) }
        let directory = URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        let edition = try LegacyClient.identify(in: directory).edition
        let wtf = try child("WTF", in: directory)
        let config = try child("Config.wtf", in: wtf)
        let configBytes = try read(config)
        let list: URL, locale: String?
        switch edition.realmList {
        case .config:
            // 5.4.8 ignores realmlist.wtf files; Config.wtf is the only source.
            let address = WTFSetting.realm.value(in: configBytes) ?? ""
            return Self(address: address, locale: nil, directory: directory, file: config, contents: configBytes)
        case .gameFolder:
            list = try child("realmlist.wtf", in: directory)
            locale = nil
        case .activeLocale:
            let data = try child("Data", in: directory)
            let locales = try FileManager.default.contentsOfDirectory(atPath: data.path).filter(TagLanguages.isLocale)
            let active: String
            if let configured = WTFSetting.locale.value(in: configBytes), !configured.isEmpty {
                guard let match = locales.first(where: { $0.caseInsensitiveCompare(configured) == .orderedSame }) else {
                    throw SettingsError.missingLocale
                }
                active = match
            } else {
                guard locales.count == 1, let installed = locales.first else { throw SettingsError.missingLocale }
                active = installed
            }
            list = try child("realmlist.wtf", in: data.appendingPathComponent(active))
            locale = active
        }
        let listBytes = try read(list)
        // These builds use realmlist.wtf even when Config.wtf names a different host.
        if let address = WTFSetting.realm.value(in: listBytes) {
            return Self(address: address, locale: locale, directory: directory, file: list, contents: listBytes)
        }
        if let address = WTFSetting.realm.value(in: configBytes) {
            return Self(address: address, locale: locale, directory: directory, file: config, contents: configBytes)
        }
        return Self(address: "", locale: locale, directory: directory, file: list, contents: listBytes)
    }

    /// Updates the single effective source, merging unrelated edits made since the sheet opened.
    public func save(address: String) throws {
        let value = address.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        guard Self.validAddress(value) else { throw SettingsError.invalidAddress }
        let current = try Self.load(from: directory)
        guard file == current.file, locale == current.locale, self.address == current.address else {
            throw SettingsError.changed
        }
        guard value != current.address else { return }
        let updated = WTFSetting.realm.replacing(in: current.contents ?? Data(), with: value)
        try current.replace(with: updated)
    }

    private static func validAddress(_ address: String) -> Bool {
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, let host = parts.first, !host.isEmpty else { return false }
        if parts.count == 2 {
            let port = parts[1]
            guard port.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(port), number > 0 else { return false }
        }
        if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            var ip = in_addr()
            return inet_pton(AF_INET, String(host), &ip) == 1
        }
        let domain = host.hasSuffix(".") ? host.dropLast() : host
        guard domain.utf8.count <= 253 else { return false }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    /// Match Windows filename casing even when the game is on a case-sensitive volume.
    private static func child(_ name: String, in directory: URL) throws -> URL {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return directory.appendingPathComponent(name) }
            throw posixError()
        }
        defer { close(fd) }
        let matches = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter {
            $0.caseInsensitiveCompare(name) == .orderedSame
        }
        guard matches.count <= 1 else { throw SettingsError.ambiguousFile(name) }
        return directory.appendingPathComponent(matches.first ?? name)
    }

    private static func read(_ file: URL) throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw SettingsError.invalidFile }
        let limit = 1 << 20
        guard info.st_size <= limit else { throw SettingsError.oversized(file.lastPathComponent) }
        let bytes = try handle.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else { throw SettingsError.oversized(file.lastPathComponent) }
        return bytes
    }

    private func replace(with updated: Data) throws {
        let folder = file.deletingLastPathComponent()
        if contents == nil, folder.lastPathComponent == "WTF",
           folder.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path {
            // A client that has never run has no WTF folder yet; it would create the same one.
            let game = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard game >= 0 else { throw Self.posixError() }
            defer { close(game) }
            guard mkdirat(game, "WTF", 0o755) == 0 || errno == EEXIST else { throw Self.posixError() }
        }
        let parent = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw Self.posixError() }
        defer { close(parent) }
        let name = file.lastPathComponent
        let temp = ".waypoint-" + UUID().uuidString
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        defer { unlinkat(parent, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: updated)
        // Pin both sides of the rename to the verified folder. Never follow a symlink.
        if contents != nil {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.posixError() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw SettingsError.invalidFile }
            guard faccessat(parent, name, W_OK, 0) == 0, fchmod(fd, info.st_mode & 0o777) == 0 else { throw Self.posixError() }
        }
        try handle.synchronize()
        try handle.close()
        guard try Self.read(file) == contents else { throw SettingsError.changed }
        let flags = contents == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(parent, temp, parent, name, flags) == 0 else { throw Self.posixError() }
    }

    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    public enum SettingsError: LocalizedError {
        case missingLocale, invalidAddress, changed, invalidFile, ambiguousFile(String), oversized(String)
        public var errorDescription: String? {
            switch self {
            case .missingLocale: return "Waypoint could not identify the active Data language folder. Select an installed language in the client first."
            case .invalidAddress: return "Enter a hostname or IPv4 address, optionally followed by a port from 1 to 65535."
            case .changed: return "The client’s server settings changed. Reopen Server Settings and try again."
            case .invalidFile: return "The selected client’s server settings must be regular files."
            case .oversized(let name): return "\(name) exceeds the 1 MiB limit for client settings."
            case .ambiguousFile(let name): return "The selected client has multiple entries named \(name)."
            }
        }
    }
}

private struct WTFSetting {
    static let locale = WTFSetting("locale")
    static let realm = WTFSetting("realmlist")
    static let graphicsAPI = WTFSetting("gxApi")
    private let expression: NSRegularExpression
    private init(_ key: String) {
        expression = try! NSRegularExpression(pattern: #"(?im)^[ \t]*set[ \t]+"# + key + ##"[ \t]+(?:"([^"\r\n]*)"|([^ \t\r\n"#]+))"##)
    }

    /// One UTF-16 code unit per byte gives regex ranges in the original file's byte offsets.
    /// No string round trip touches comments or other settings in legacy encodings.
    private func ranges(in bytes: Data) -> [Range<Int>] {
        let bom = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
        let text = String(decoding: bytes.dropFirst(bom).map(UInt16.init), as: UTF16.self)
        return expression.matches(in: text, range: NSRange(location: 0, length: bytes.count - bom)).map { match in
            let quoted = match.range(at: 1)
            let range = quoted.location == NSNotFound ? match.range(at: 2) : quoted
            return (bom + range.location)..<(bom + NSMaxRange(range))
        }
    }

    func value(in bytes: Data?) -> String? {
        guard let bytes, let last = ranges(in: bytes).last else { return nil }
        return String(decoding: bytes[last], as: UTF8.self)
    }

    func replacing(in bytes: Data, with value: String) -> Data {
        var result = bytes
        let matches = ranges(in: bytes)
        if matches.isEmpty {
            let newline: [UInt8]
            if bytes.contains(10) { newline = bytes.range(of: Data([13, 10])) != nil ? [13, 10] : [10] }
            else { newline = bytes.contains(13) ? [13] : [13, 10] }
            let endsInNewline = bytes.last == 10 || bytes.last == 13
            let empty = bytes.isEmpty || bytes == Data([0xef, 0xbb, 0xbf])
            if !empty && !endsInNewline { result.append(contentsOf: newline) }
            result.append(contentsOf: "SET realmlist \"\(value)\"".utf8)
            if empty || endsInNewline { result.append(contentsOf: newline) }
        } else {
            for match in matches.reversed() { result.replaceSubrange(match, with: value.utf8) }
        }
        return result
    }
}

extension LegacyServerSettings {
    /// The graphics API the player's Config.wtf names, if any. Read before launch.
    static func configuredGraphicsAPI(in gameDirectory: URL) -> String? {
        guard let resolved = realpath(gameDirectory.path, nil) else { return nil }
        defer { free(resolved) }
        let directory = URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
        guard let wtf = try? child("WTF", in: directory), let config = try? child("Config.wtf", in: wtf),
              let bytes = try? read(config), let api = WTFSetting.graphicsAPI.value(in: bytes), !api.isEmpty else { return nil }
        return api
    }
}
