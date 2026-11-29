import Foundation
import HealthKit
import Security

/// Persisted user settings. Token goes to the Keychain, everything else to
/// UserDefaults — a bearer token in a plist is readable from a backup.
struct AppSettings {
    private static let urlKey = "hc.serverURL"
    private static let enabledKey = "hc.automationEnabled"
    // G-05: there used to be an `hc.enabledTypes` key here. Nothing ever wrote it
    // and nothing read it, so it promised a per-type selection the app does not
    // have: no screen sets it, and a reader that trusted a stale value would stop
    // collecting a type silently — with no control on the phone to turn it back on.
    // Per-type selection belongs to a feature with its own UI and tests; the core
    // seam for it already exists (`Collector(types:)`).

    static var serverURL: String {
        // No default address: an app that ships with one sends measurements to
        // whatever host the author had in mind, and a typo looks like success.
        // Empty means "not configured" and the runtime refuses to send.
        get { UserDefaults.standard.string(forKey: urlKey) ?? "" }
        set { UserDefaults.standard.setValue(newValue, forKey: urlKey) }
    }

    static var automationEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.setValue(newValue, forKey: enabledKey) }
    }

    // MARK: Token (Keychain)

    private static let service = "com.braintimebox.healthcollector"
    private static let account = "server-token"

    /// Why a Keychain operation did not happen. `OSStatus` is kept: a token that
    /// looks saved and was not is exactly the failure this replaces.
    enum KeychainError: Error, Equatable, CustomStringConvertible {
        case status(OSStatus)
        case encoding

        var description: String {
            switch self {
            case .status(let code):
                let text = SecCopyErrorMessageString(code, nil) as String? ?? "OSStatus \(code)"
                return "Keychain: \(text) (\(code))"
            case .encoding:
                return "Keychain: stored token is not valid UTF-8"
            }
        }
    }

    /// The three states a Keychain read can end in. They used to be one: a getter
    /// returned `""` both for "nothing saved" and for "the store refused to
    /// answer", and every screen judged storage by `!token.isEmpty` — so a broken
    /// Keychain was indistinguishable from an unconfigured app, and a token that
    /// failed to save looked exactly like one that was never entered.
    enum TokenState: Equatable {
        /// No item in the Keychain. A user decision, not a fault.
        case absent
        /// An item is stored and readable.
        case present
        /// The store answered with an error; nothing can be said about the token.
        case unavailable(KeychainError)

        var label: String {
            switch self {
            case .absent: return "not set"
            case .present: return "stored in Keychain"
            case .unavailable(let error): return "unreadable — \(error)"
            }
        }
    }

    /// The one way the app asks "is there a token?". No boolean shortcut: `false`
    /// means either "absent" or "unreadable", and those need different sentences.
    static var tokenState: TokenState {
        switch readKeychain() {
        case .success(let value): return value == nil ? .absent : .present
        case .failure(let error): return .unavailable(error)
        }
    }

    /// The value, with the distinction kept: `.success(nil)` is "nothing saved".
    static func readToken() -> Result<String?, KeychainError> { readKeychain() }

    /// The write path the UI uses: an error here is shown, not dropped.
    static func setToken(_ value: String) -> Result<Void, KeychainError> { writeKeychain(value) }

    private static func readKeychain() -> Result<String?, KeychainError> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let text = String(data: data, encoding: .utf8) else {
                return .failure(.encoding)
            }
            return .success(text)
        case errSecItemNotFound:
            // Nothing has been saved yet. That is a state, not a failure.
            return .success(nil)
        default:
            return .failure(.status(status))
        }
    }

    private static func writeKeychain(_ value: String) -> Result<Void, KeychainError> {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        // A delete that fails for any reason other than "absent" means the old token
        // is still there; adding another would leave two items and an ambiguous read.
        let deleted = SecItemDelete(base as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            return .failure(.status(deleted))
        }
        guard !value.isEmpty else { return .success(()) }
        var query = base
        query[kSecValueData as String] = Data(value.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = SecItemAdd(query as CFDictionary, nil)
        return added == errSecSuccess ? .success(()) : .failure(.status(added))
    }
}

/// Read-only lookups for the Browse tab. Bulk reads only — it never writes.
struct BrowseSample: Identifiable {
    let id = UUID()
    let type: String
    let title: String
    let value: Double
    let unit: String
    let date: Date
    let source: String
}

final class HealthKitBrowse {
    /// Not private: the workout/sleep extensions live in their own file, and
    /// the alternative — a second HKHealthStore — would double every query.
    let store = HKHealthStore()

    struct Metric {
        let wire: String
        let title: String
        let unit: String
        let sample: HKSampleType
        let identifier: String
    }

    /// Only types the collector already reads: the UI must not imply access to
    /// data the app never asked permission for.
    lazy var metrics: [Metric] = {
        var out: [Metric] = []
        func add(_ id: HKQuantityTypeIdentifier, _ wire: String, _ title: String, _ unit: String) {
            guard let type = HKObjectType.quantityType(forIdentifier: id) else { return }
            out.append(Metric(wire: wire, title: title, unit: unit, sample: type, identifier: id.rawValue))
        }
        add(.heartRateVariabilitySDNN, "heart_rate_variability_sdnn", "HRV (SDNN)", "ms")
        add(.heartRate, "heart_rate", "Heart Rate", "bpm")
        add(.restingHeartRate, "resting_heart_rate", "Resting Heart Rate", "bpm")
        add(.respiratoryRate, "respiratory_rate", "Respiratory Rate", "br/min")
        add(.stepCount, "step_count", "Steps", "count")
        add(.activeEnergyBurned, "active_energy", "Active Energy", "kcal")
        return out
    }()

    /// Latest values per metric, newest sample only. A metric with no samples is
    /// omitted — the UI shows "no data", never a fabricated zero.
    func latest(for metric: Metric) async -> BrowseSample? {
        await withCheckedContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: metric.sample,
                predicate: nil,
                limit: 1,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]
            ) { _, samples, _ in
                guard let quantity = samples?.first as? HKQuantitySample else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: BrowseSample(
                    type: metric.wire,
                    title: metric.title,
                    value: quantity.quantity.doubleValue(for: Self.unit(for: metric)),
                    unit: metric.unit,
                    date: quantity.endDate,
                    source: quantity.sourceRevision.source.name
                ))
            }
            store.execute(query)
        }
    }

    func history(for metric: Metric, since: Date, limit: Int = 500) async -> [BrowseSample] {
        await withCheckedContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictEndDate)
            let query = HKSampleQuery(
                sampleType: metric.sample,
                predicate: predicate,
                limit: limit,
                sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)]
            ) { _, samples, _ in
                let rows = (samples as? [HKQuantitySample] ?? []).map { sample in
                    BrowseSample(
                        type: metric.wire,
                        title: metric.title,
                        value: sample.quantity.doubleValue(for: Self.unit(for: metric)),
                        unit: metric.unit,
                        date: sample.endDate,
                        source: sample.sourceRevision.source.name
                    )
                }
                continuation.resume(returning: rows)
            }
            store.execute(query)
        }
    }

    static func unit(for metric: Metric) -> HKUnit {
        switch metric.identifier {
        case HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue:
            return .secondUnit(with: .milli)
        case HKQuantityTypeIdentifier.heartRate.rawValue,
             HKQuantityTypeIdentifier.restingHeartRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())
        case HKQuantityTypeIdentifier.respiratoryRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())
        case HKQuantityTypeIdentifier.activeEnergyBurned.rawValue:
            return .kilocalorie()
        default:
            return .count()
        }
    }
}
