import Foundation
import Testing
@testable import WaypointCore

struct LegacyServerSettingsTests {
    private func fixture(_ test: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try makeLegacyFixture(at: root)
        let language = root.appendingPathComponent("Data/enUS")
        let wtf = root.appendingPathComponent("WTF")
        try FileManager.default.createDirectory(at: language, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtf, withIntermediateDirectories: true)
        try test(root, language.appendingPathComponent("realmlist.wtf"), wtf.appendingPathComponent("Config.wtf"))
    }

    @Test func activeLocaleWinsAndOnlyAddressBytesChange() throws {
        try fixture { root, list, config in
            let other = root.appendingPathComponent("Data/frFR")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let french = Data("set realmlist fr.example".utf8)
            try french.write(to: other.appendingPathComponent("realmlist.wtf"))
            let configBytes = Data("SET locale \"enUS\"\nSET realmList \"config.example\"\n".utf8)
            try configBytes.write(to: config)
            let prefix = Data([0xef, 0xbb, 0xbf])
            let suffix = Data([0xff, 13, 10])
            let template = " SeT  ReAlMlIsT\t\"%@\"  # note\r\nset realmlist %@\r\nset patchlist old.example\r\n# set realmlist "
            func bytes(_ a: String, _ b: String) -> Data {
                prefix + Data(String(format: template, a, b).utf8) + suffix
            }
            try bytes("first.example", "last.example").write(to: list)
            let view = try LegacyServerSettings.load(from: root)
            #expect(view.address == "last.example")
            #expect(view.locale == "enUS")
            try view.save(address: "fan.example:3725")
            #expect(try Data(contentsOf: list) == bytes("fan.example:3725", "fan.example:3725"))
            #expect(try Data(contentsOf: config) == configBytes)
            #expect(try Data(contentsOf: other.appendingPathComponent("realmlist.wtf")) == french)
        }
    }

    @Test func fallbackConfigMergesUnrelatedConcurrentEdits() throws {
        try fixture { root, list, config in
            let before = "SET locale \"enUS\"\nSET realmlist old.example"
            try Data(before.utf8).write(to: config)
            try Data("# no server\nset patchlist old.example\n".utf8).write(to: list)
            let view = try LegacyServerSettings.load(from: root)
            #expect(view.address == "old.example")
            try Data((before + "\nSET gxApi \"D3D9\"\n").utf8).write(to: config)
            try view.save(address: "127.0.0.1:3724")
            #expect(try String(contentsOf: config, encoding: .utf8) == "SET locale \"enUS\"\nSET realmlist 127.0.0.1:3724\nSET gxApi \"D3D9\"\n")
            #expect(try String(contentsOf: list, encoding: .utf8) == "# no server\nset patchlist old.example\n")
        }
    }

    @Test func createsLocaleFileOnlyOnSaveAndRejectsChangedSource() throws {
        try fixture { root, list, config in
            let view = try LegacyServerSettings.load(from: root)
            #expect(view.address.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: list.path))
            try view.save(address: "localhost")
            #expect(try String(contentsOf: list, encoding: .utf8) == "SET realmlist \"localhost\"\r\n")
            let edited = try LegacyServerSettings.load(from: root)
            try FileManager.default.removeItem(at: list)
            try Data("SET realmlist localhost\n".utf8).write(to: config)
            #expect(throws: (any Error).self) { try edited.save(address: "other.example") }
            #expect(try String(contentsOf: config, encoding: .utf8) == "SET realmlist localhost\n")
        }
    }

    @Test func rejectsInvalidEndpointAndConflictingEdit() throws {
        try fixture { root, list, _ in
            try Data("set realmlist old.example".utf8).write(to: list)
            let view = try LegacyServerSettings.load(from: root)
            for value in ["", "http://host", "user@host", "host:", "host:0", "host:65536", "bad host",
                          "host:abc", "-bad.example", "bad..example", "333.1.1.3", "::1", "good\nSET gxApi bad"] {
                #expect(throws: (any Error).self) { try view.save(address: value) }
            }
            #expect(try String(contentsOf: list, encoding: .utf8) == "set realmlist old.example")
            try Data("set realmlist new.example".utf8).write(to: list)
            #expect(throws: (any Error).self) { try view.save(address: "third.example") }
            #expect(try String(contentsOf: list, encoding: .utf8) == "set realmlist new.example")
        }
    }

    @Test func rejectsOversizedSettingsBeforeEditing() throws {
        try fixture { root, list, config in
            let bytes = Data(repeating: 65, count: (1 << 20) + 1)
            for file in [list, config] {
                try bytes.write(to: file)
                #expect(throws: (any Error).self) { try LegacyServerSettings.load(from: root) }
                #expect(try Data(contentsOf: file) == bytes)
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    @Test func rejectsUnsafeLocaleAmbiguitySymlinkAndWrongBuild() throws {
        try fixture { root, list, config in
            let other = root.appendingPathComponent("Data/frFR")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            #expect(throws: (any Error).self) { try LegacyServerSettings.load(from: root) }
            try Data("SET locale \"../../other\"".utf8).write(to: config)
            #expect(throws: (any Error).self) { try LegacyServerSettings.load(from: root) }
            try Data("SET locale enUS".utf8).write(to: config)
            let view = try LegacyServerSettings.load(from: root)
            let untouched = root.appendingPathComponent("outside.wtf")
            try Data("secret".utf8).write(to: untouched)
            try FileManager.default.createSymbolicLink(at: list, withDestinationURL: untouched)
            #expect(throws: (any Error).self) { try view.save(address: "fan.example") }
            #expect(try String(contentsOf: untouched, encoding: .utf8) == "secret")
            try FileManager.default.removeItem(at: list)
            try Data("wrong executable".utf8).write(to: root.appendingPathComponent("Wow.exe"))
            #expect(throws: (any Error).self) { try view.save(address: "fan.example") }
            #expect(!FileManager.default.fileExists(atPath: list.path))
        }
    }

    @Test func olderReleasesEditTheGameFolderRealmList() throws {
        for edition in [LegacyClient.Edition.vanilla, .burningCrusade] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try makeLegacyFixture(at: root, edition: edition)
            let wtf = root.appendingPathComponent("WTF")
            try FileManager.default.createDirectory(at: wtf, withIntermediateDirectories: true)
            let config = wtf.appendingPathComponent("Config.wtf")
            let configBytes = Data("SET realmList \"config.example\"\r\nSET gxWindow \"1\"\r\n".utf8)
            try configBytes.write(to: config)
            // A locale folder's file is not what these builds read.
            let locale = root.appendingPathComponent("Data/enGB")
            try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
            let stray = Data("set realmlist stray.example".utf8)
            try stray.write(to: locale.appendingPathComponent("realmlist.wtf"))
            let list = root.appendingPathComponent("realmlist.wtf")
            try Data("set realmlist old.example\r\nset patchlist old.example\r\n".utf8).write(to: list)
            let view = try LegacyServerSettings.load(from: root)
            #expect(view.address == "old.example" && view.locale == nil)
            try view.save(address: "127.0.0.1:37241")
            #expect(try String(contentsOf: list, encoding: .utf8) == "set realmlist 127.0.0.1:37241\r\nset patchlist old.example\r\n")
            #expect(try Data(contentsOf: config) == configBytes)
            #expect(try Data(contentsOf: locale.appendingPathComponent("realmlist.wtf")) == stray)
            // Without realmlist.wtf the Config.wtf entry is the one in effect.
            try FileManager.default.removeItem(at: list)
            #expect(try LegacyServerSettings.load(from: root).address == "config.example")
        }
    }

    @Test func mistsEditsOnlyConfigAndCreatesItForAClientThatNeverRan() throws {
        for edition in [LegacyClient.Edition.mists] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try makeLegacyFixture(at: root, edition: edition)
            let wtf = root.appendingPathComponent("WTF")
            let config = wtf.appendingPathComponent("Config.wtf")
            let fresh = try LegacyServerSettings.load(from: root)
            #expect(fresh.address.isEmpty && fresh.locale == nil)
            try fresh.save(address: "logon.example")
            #expect(try String(contentsOf: config, encoding: .utf8) == "SET realmlist \"logon.example\"\r\n")
            let locale = root.appendingPathComponent("Data/enUS")
            try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
            let stray = Data("set realmlist stray.example".utf8)
            try stray.write(to: locale.appendingPathComponent("realmlist.wtf"))
            let before = "SET locale \"enUS\"\nSET realmlist \"logon.example\"\nSET gxApi \"D3D11\"\n"
            try Data(before.utf8).write(to: config)
            let view = try LegacyServerSettings.load(from: root)
            #expect(view.address == "logon.example")
            try view.save(address: "172.29.44.11")
            #expect(try String(contentsOf: config, encoding: .utf8)
                    == before.replacingOccurrences(of: "logon.example", with: "172.29.44.11"))
            #expect(try Data(contentsOf: locale.appendingPathComponent("realmlist.wtf")) == stray)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("realmlist.wtf").path))
        }
    }

    @Test func cataclysmPrefersTheActiveLocaleRealmListLikeWrath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try makeLegacyFixture(at: root, edition: .cataclysm)
        let locale = root.appendingPathComponent("Data/enUS")
        let wtf = root.appendingPathComponent("WTF")
        try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: wtf, withIntermediateDirectories: true)
        let config = wtf.appendingPathComponent("Config.wtf")
        let list = locale.appendingPathComponent("realmlist.wtf")
        // The packaged 4.3.4 clients have no realmlist.wtf: Config.wtf is in effect.
        try Data("SET locale \"enUS\"\nSET realmlist \"config.example\"\n".utf8).write(to: config)
        let view = try LegacyServerSettings.load(from: root)
        #expect(view.address == "config.example" && view.locale == "enUS")
        try view.save(address: "172.29.43.11")
        #expect(try String(contentsOf: config, encoding: .utf8) == "SET locale \"enUS\"\nSET realmlist \"172.29.43.11\"\n")
        #expect(!FileManager.default.fileExists(atPath: list.path))
        // Once there is one, the client uses it over Config.wtf.
        try Data("set realmlist list.example\r\n".utf8).write(to: list)
        let preferred = try LegacyServerSettings.load(from: root)
        #expect(preferred.address == "list.example")
        try preferred.save(address: "logon.example:3724")
        #expect(try String(contentsOf: list, encoding: .utf8) == "set realmlist logon.example:3724\r\n")
        #expect(try String(contentsOf: config, encoding: .utf8).contains("172.29.43.11"))
    }
}
