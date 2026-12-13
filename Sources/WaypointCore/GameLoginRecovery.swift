import CryptoKit
import Foundation

/// Rejected launcher handoffs, scoped to the exact credential, account and region.
public struct GameLoginRecovery: Codable, Equatable, Sendable {
    enum Action: Equatable {
        case refresh, signInAgain
    }

    public enum Play: Equatable {
        case useCached(LoginToken)
        case signIn(replacing: LoginToken?)
        case signInAgain
    }

    private struct Rejection: Codable, Equatable, Sendable {
        var fingerprint: Data
        var needsManualSignIn: Bool
    }

    private var rejections: [String: [Region: Rejection]] = [:]

    public func nextPlay(cached: LoginToken?, region: Region) -> Play {
        guard let cached else { return .signIn(replacing: nil) }
        switch action(for: cached, region: region) {
        case .refresh: return .signIn(replacing: cached)
        case .signInAgain: return .signInAgain
        case nil: return .useCached(cached)
        }
    }

    func action(for token: LoginToken, region: Region) -> Action? {
        guard let rejection = rejections[token.accountID]?[region],
              rejection.fingerprint == Self.fingerprint(token) else { return nil }
        return rejection.needsManualSignIn ? .signInAgain : .refresh
    }

    public mutating func reject(_ token: LoginToken, region: Region, needsManualSignIn: Bool) {
        rejections[token.accountID, default: [:]][region] = Rejection(
            fingerprint: Self.fingerprint(token), needsManualSignIn: needsManualSignIn)
    }

    mutating func recordRejection(of token: LoginToken, region: Region, usedCache: Bool, saved: Bool,
                                  replacing rejected: LoginToken?) {
        if saved {
            reject(token, region: region, needsManualSignIn: !usedCache)
        } else if let rejected, action(for: rejected, region: region) == .refresh {
            // The next Play may still find the old token if Keychain couldn't
            // save its replacement. One failed refresh is enough.
            reject(rejected, region: region, needsManualSignIn: true)
        }
    }

    mutating func clear(for token: LoginToken, region: Region) {
        guard action(for: token, region: region) != nil else { return }
        rejections[token.accountID]?[region] = nil
        if rejections[token.accountID]?.isEmpty == true { remove(owner: token.accountID) }
    }

    public mutating func remove(owner: String) {
        rejections.removeValue(forKey: owner)
    }

    static func fingerprint(_ token: LoginToken) -> Data {
        Data(SHA256.hash(data: Data(token.value.utf8)))
    }

    public func hasRejection(owner: String, region: Region) -> Bool {
        rejections[owner]?[region] != nil
    }

    /// Saving a WoW ticket replaces the vault's one slot across its regions.
    /// Drop hints for older fingerprints, keeping an identical ticket scoped
    /// until a fresh sign-in specifically reauthorizes it in that region.
    mutating func savedReplacement(_ token: LoginToken) {
        let fingerprint = Self.fingerprint(token)
        rejections[token.accountID] = rejections[token.accountID]?.filter { $0.value.fingerprint == fingerprint }
    }

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "verifiedHearthstoneLoginRecovery"),
              let store = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return store
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: "verifiedHearthstoneLoginRecovery")
    }
}
