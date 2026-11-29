import Foundation

/// What HealthKit answered for background delivery, **per requested sample type**.
///
/// Why this is a report and not a flag
/// -----------------------------------
/// The panel used to show one boolean: `.enabled` only when every type enabled,
/// `.disabled` otherwise. That answer cannot be acted on — "disabled" does not say
/// whether one type or all eight failed, and the one type that silently refuses
/// (a category type like sleep, or a type the user turned off in Health) is
/// exactly the type whose absence is invisible later, because a missed wake-up
/// looks like a quiet day.
///
/// The report keeps the refusal attached to the type name. It still does not claim
/// a cause: `enableBackgroundDelivery` answers `errorAuthorizationDenied` both for
/// a missing entitlement and for a user denial, and `false` carries no detail at
/// all — so the cause travels only when HealthKit supplied an error text, and the
/// report says "refused" otherwise.
public struct BackgroundDeliveryReport: Equatable {
    /// One answer per sample type the app asked about, keyed by the wire type the
    /// mapping belongs to (`sleep_analysis` stands for all seven sleep stages,
    /// because they share one `HKObjectType` and one delivery switch).
    public struct Outcome: Equatable {
        public let enabled: Bool
        /// HealthKit's own error text, when it gave one. Never invented.
        public let error: String?

        public init(enabled: Bool, error: String? = nil) {
            self.enabled = enabled
            self.error = error
        }
    }

    public let outcomes: [String: Outcome]

    public init(outcomes: [String: Outcome] = [:]) {
        self.outcomes = outcomes
    }

    /// Nothing has been asked yet — the observers run at launch, so this is the
    /// state of the first seconds of a process, not a defect.
    public static let unknown = BackgroundDeliveryReport()

    public var asked: Int { outcomes.count }

    /// Types HealthKit refused, in a stable order so a test and a screen agree.
    public var refusedTypes: [String] {
        outcomes.filter { !$0.value.enabled }.keys.sorted()
    }

    public var enabledTypes: [String] {
        outcomes.filter { $0.value.enabled }.keys.sorted()
    }

    /// HealthKit's error text for a refused type, if it supplied one.
    public func reason(for type: String) -> String? {
        outcomes[type]?.error
    }

    /// The rounded-up state, derived rather than recorded: all enabled, some
    /// refused, or nothing asked yet. `unavailable` is never produced here — it is
    /// a statement about the build's profile, and this file only knows what
    /// HealthKit answered at runtime.
    public var state: BackgroundDeliveryState {
        guard !outcomes.isEmpty else { return .unknown }
        return outcomes.values.allSatisfy { $0.enabled } ? .enabled : .disabled
    }

    /// A line the panel can show without a second lookup: which types were refused,
    /// how many, and the first error text HealthKit gave.
    public var label: String {
        switch state {
        case .unknown:
            return BackgroundDeliveryState.unknown.label
        case .enabled:
            return "enabled (\\(asked) of \\(asked) types)"
        case .disabled:
            let refused = refusedTypes
            let names = refused.joined(separator: ", ")
            let firstReason = refused.compactMap { reason(for: $0) }.first
            let base = "refused for \\(refused.count) of \\(asked) types: \\(names)"
            guard let firstReason else { return base }
            return "\\(base) — HealthKit: \\(firstReason)"
        case .unavailable:
            return BackgroundDeliveryState.unavailable.label
        }
    }
}
