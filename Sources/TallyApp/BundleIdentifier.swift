import Foundation

/// Tally's bundle identifier names its preferences domain and Keychain service. Builds before Developer ID signing used
/// `legacy`; their data moves to `current` once, the first time the new build reads it.
enum BundleIdentifier {
    static let current = "tech.maxanderson.tally"
    static let legacy = "net.maxanderson.tally"

    /// Moves the legacy preferences domain to the current one unless the current domain already has values. Run it
    /// before anything reads `UserDefaults.standard`.
    static func migratePreferences(_ domains: any PersistentDomains = UserDefaults.standard) {
        guard domains.persistentDomain(forName: current)?.isEmpty ?? true,
              var values = domains.persistentDomain(forName: legacy) else { return }
        // macOS keeps the launch-at-login registration per bundle identifier, so the legacy registration does not
        // apply to this build. Dropping the flag lets first-launch setup register the current identifier.
        values.removeValue(forKey: "loginSetupCompleted")
        domains.setPersistentDomain(values, forName: current)
        domains.removePersistentDomain(forName: legacy)
    }
}

protocol PersistentDomains {
    func persistentDomain(forName domainName: String) -> [String: Any]?
    func setPersistentDomain(_ domain: [String: Any], forName domainName: String)
    func removePersistentDomain(forName domainName: String)
}

extension UserDefaults: PersistentDomains {}
