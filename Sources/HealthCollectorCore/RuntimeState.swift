import Foundation

/// Whether a pass is happening right now. Kept apart from `ConnectionState` on
/// purpose: a pass can collect while no endpoint is configured, and the previous
/// batch can still be in flight while collection fails. Collapsing these into one
/// value is how "automatic collection is on" starts hiding a dead pipeline.
public enum CollectionState: Equatable, Sendable {
    case idle
    case running
    /// Not collecting because the automation switch is off — a decision, not a fault.
    case disabled
    case failed(String)

    public var label: String {
        switch self {
        case .idle: return "idle"
        case .running: return "running"
        case .disabled: return "off (automatic collection disabled)"
        case .failed(let message): return "failed: \(message)"
        }
    }
}

/// The result of the last `Test connection`, as a fact rather than a sentence the
/// view layer assembles.
public enum ConnectionState: Equatable, Sendable {
    case notChecked
    case ok(Int)
    case httpError(Int)
    case unreachable(String)
    case notConfigured(String)
    /// The endpoint is fine but the Keychain would not hand over the token, so no
    /// request could carry credentials. Kept apart from `httpError(401)`: one is a
    /// local storage fault, the other is the server rejecting a credential that
    /// did arrive, and they are fixed by different actions.
    case credentialUnavailable(String)

    public var label: String {
        switch self {
        case .notChecked: return "not checked"
        case .ok(let code): return "ok (\(code))"
        case .httpError(let code): return "HTTP \(code)"
        case .unreachable(let message): return "unreachable: \(message)"
        case .notConfigured(let reason): return "not configured: \(reason)"
        case .credentialUnavailable(let reason): return "token unavailable: \(reason)"
        }
    }

    public var isSuccess: Bool {
        if case .ok = self { return true }
        return false
    }
}

/// Единственное место, где значение состояния соединения и его текст
/// рождаются вместе. Приложение передаёт сырые факты (ошибку Keychain,
/// HTTP-ответ), а не имена case'ов — так бейдж и алерт не могут
/// показывать разные формулировки для одной неисправности, а значение
/// и текст не могут расходиться после правки одной строки.
public extension ConnectionState {
    /// Keychain не отдал токен — локальная неисправность, а не ответ сервера.
    /// Состояние и сообщение производятся из одного источника:
    /// `fault.state.label == fault.message` для одной и той же ошибки.
    static func credentialFault(_ error: Error) -> (state: ConnectionState, message: String) {
        let state = ConnectionState.credentialUnavailable("\(error)")
        return (state, state.label)
    }

    /// Результат пробы сервера. Статус без кода недостоверен, поэтому
    /// успешный автоматический проход (вернул `accepted`, не HTTP-код) не
    /// fabricates `.ok` — эта фабрика вызывается только из `testServer`.
    static func from(statusCode: Int) -> ConnectionState {
        (200...299).contains(statusCode)
            ? .ok(statusCode)
            : .httpError(statusCode)
    }

    /// Сетевая недоступность — текст тоже из Core, а не литерала в приложении.
    static func unreachable(_ error: Error) -> ConnectionState {
        .unreachable(error.localizedDescription)
    }
}

extension PermissionState {
    public var label: String {
        switch self {
        case .unknown: return "not requested"
        case .requested: return "requested (read status is not observable on iOS)"
        case .full: return "full"
        case .partial: return "partial"
        case .denied: return "denied"
        }
    }
}

extension BackgroundDeliveryState {
    public var label: String {
        switch self {
        case .unknown: return "unknown (not observable)"
        case .enabled: return "enabled"
        case .disabled: return "disabled"
        case .unavailable: return "unavailable (no entitlement in this profile)"
        }
    }
}

/// Everything the interface may show, in one typed object.
///
/// The app used to keep a parallel `Snapshot` of strings next to the core's
/// `CollectorStatus`, and the visible "Background delivery" line was a literal in
/// that copy: filling the core's field could never change what the user saw. Here
/// the core type is the only holder of the numbers, and the strings are derived.
public struct RuntimeState: Equatable {
    public var permission: PermissionState
    public var backgroundDelivery: BackgroundDeliveryState
    /// Per-type answer behind `backgroundDelivery`. Optional because the core type
    /// stays useful without it (tests, and any caller that only has the verdict);
    /// when present it is the one that can say *which* type was refused.
    public var backgroundDeliveryReport: BackgroundDeliveryReport?
    public var collection: CollectionState
    public var connection: ConnectionState
    /// Когда состояние соединения последнее раз обновлялось. Без метки времени
    /// `ok (200)` — это вчерашняя проверка, а не текущая; экран не должен
    /// показывать зелёный бейдж без признака давности.
    public var connectionCheckedAt: Date?
    public var automationEnabled: Bool
    public var trigger: CollectionTrigger?
    public var lastRunAt: Date?
    public var lastRunCollected: Int
    public var lastRunAccepted: Int
    public var status: CollectorStatus?

    public init(
        permission: PermissionState = .unknown,
        backgroundDelivery: BackgroundDeliveryState = .unknown,
        backgroundDeliveryReport: BackgroundDeliveryReport? = nil,
        collection: CollectionState = .idle,
        connection: ConnectionState = .notChecked,
        connectionCheckedAt: Date? = nil,
        automationEnabled: Bool = true,
        trigger: CollectionTrigger? = nil,
        lastRunAt: Date? = nil,
        lastRunCollected: Int = 0,
        lastRunAccepted: Int = 0,
        status: CollectorStatus? = nil
    ) {
        self.permission = permission
        self.backgroundDelivery = backgroundDelivery
        self.backgroundDeliveryReport = backgroundDeliveryReport
        self.collection = collection
        self.connection = connection
        self.connectionCheckedAt = connectionCheckedAt
        self.automationEnabled = automationEnabled
        self.trigger = trigger
        self.lastRunAt = lastRunAt
        self.lastRunCollected = lastRunCollected
        self.lastRunAccepted = lastRunAccepted
        self.status = status
    }

    // MARK: - Read-only view of the persisted status

    public var queueDepth: Int { status?.queueDepth ?? 0 }
    public var deadCount: Int { status?.deadLettered ?? 0 }
    public var oldestPending: TimeInterval? { status?.oldestPendingAge }
    public var lastSuccessAt: Date? { status?.lastSuccessAt }
    public var lastNewRowAt: Date? { status?.lastNewRowAt }
    public var fullHistoryTypes: [String] { status?.fullHistoryTypes ?? [] }
    public var verdict: CollectorStatus.Verdict? { status?.verdict }

    /// The failure the user must see: a collection error wins over a stored one,
    /// because it is the newer fact.
    public var lastError: String? {
        if case .failed(let message) = collection { return message }
        return status?.lastError
    }

    public var permissionLabel: String { permission.label }
    /// The per-type sentence when we have it (it names the refused types), the
    /// bare state when we do not.
    public var backgroundLabel: String { backgroundDeliveryReport?.label ?? backgroundDelivery.label }
    /// Types HealthKit refused background delivery for. Empty also means "not
    /// asked yet", which is why the label — not this list — is what the screen says.
    public var backgroundRefusedTypes: [String] { backgroundDeliveryReport?.refusedTypes ?? [] }
    public var connectionLabel: String { connection.label }
    public var triggerLabel: String { trigger?.label ?? "-" }
}
