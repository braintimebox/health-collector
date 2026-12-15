import XCTest
@testable import HealthCollectorCore

/// Phase 2 (Health Collector 2.1) core fixes: G-09 dead-letter cleanup, G-10
/// per-type background delivery, G-11 diagnostics export + G-04's local-fault
/// connection state.
///
/// Each case names the gap it locks. These are compiled and run by `swift test` on
/// CI — the phone-side call sites (Keychain, HealthKit, SwiftUI) are *not* covered
/// here and cannot be on this host; see PHASE2_FIXES.md for the honest split.
final class Phase2FixesTests: XCTestCase {

    private func makeStore(_ dir: TempDirectory) throws -> OutboxStore {
        try OutboxStore(directory: try dir.child("outbox"))
    }

    /// Marks every row in the store dead, the way a permanent 4xx does.
    private func killEveryRow(_ store: OutboxStore, at now: Date) throws {
        let decisions = Dictionary(uniqueKeysWithValues: store.all.map {
            ($0.key, Settlement.dead(error: "HTTP 422: unit not recognised"))
        })
        try store.settle(decisions, now: now)
    }

    // MARK: - G-09: dead rows are pruned by age and by count

    func test_G09_deadRowsOlderThanRetentionAreDropped() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        for index in 0..<3 {
            try store.enqueue(.insert(makeRecord(index)), now: t0.addingTimeInterval(Double(index)))
        }
        try killEveryRow(store, at: t0.addingTimeInterval(10))
        XCTAssertEqual(store.deadCount, 3)

        let now = t0.addingTimeInterval(OutboxStore.deadRetention + 60)
        let removed = try store.pruneDead(now: now)
        XCTAssertEqual(removed, 3, "a row refused a month ago is history, not queue")
        XCTAssertEqual(store.deadCount, 0)
    }

    func test_G09_deadRowsInsideRetentionStayAsEvidence() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        try store.enqueue(.insert(makeRecord(1)), now: t0)
        try killEveryRow(store, at: t0.addingTimeInterval(10))

        let now = t0.addingTimeInterval(24 * 3600)
        XCTAssertEqual(try store.pruneDead(now: now), 0,
                       "the reason a payload was refused must still be readable tomorrow")
        XCTAssertEqual(store.deadCount, 1)
        XCTAssertEqual(store.all.first?.lastError, "HTTP 422: unit not recognised")
    }

    func test_G09_deadRowsAreCappedByCountKeepingTheNewest() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        for index in 0..<10 {
            try store.enqueue(.insert(makeRecord(index)), now: t0.addingTimeInterval(Double(index)))
        }
        try killEveryRow(store, at: t0.addingTimeInterval(100))
        let newestKeys = Set(store.all.sorted { $0.createdAt > $1.createdAt }.prefix(3).map { $0.key })

        let now = t0.addingTimeInterval(3600)
        XCTAssertEqual(try store.pruneDead(now: now, keeping: 3), 7,
                       "age alone does not bound a burst: a thousand rows refused in one hour all sit inside the retention window")
        XCTAssertEqual(store.deadCount, 3)
        XCTAssertEqual(Set(store.all.map { $0.key }), newestKeys, "the cap keeps the most recent refusals")
    }

    func test_G09_deadPruneNeverTouchesPendingInflightOrAcked() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        try store.enqueue(.insert(makeRecord(1)), now: t0)                       // stays pending
        try store.enqueue(.insert(makeRecord(2)), now: t0.addingTimeInterval(1))  // becomes dead
        try store.enqueue(.insert(makeRecord(3)), now: t0.addingTimeInterval(2))  // becomes acked
        try store.enqueue(.insert(makeRecord(4)), now: t0.addingTimeInterval(3))  // becomes inflight

        let deadKey = store.all[1].key
        let ackedKey = store.all[2].key
        let inflightKey = store.all[3].key
        try store.settle([deadKey: .dead(error: "permanent")], now: t0.addingTimeInterval(10))
        try store.settle([ackedKey: .accepted], now: t0.addingTimeInterval(10))
        try store.claim(now: t0.addingTimeInterval(10), limit: 50)   // marks the due pending rows inflight

        let now = t0.addingTimeInterval(OutboxStore.deadRetention * 2)
        _ = try store.pruneDead(now: now)

        XCTAssertEqual(store.deadCount, 0)
        XCTAssertNotNil(store.entry(forKey: inflightKey), "an inflight row is someone's in-progress send")
        XCTAssertNotNil(store.entry(forKey: ackedKey), "acked rows belong to pruneAcked, not here")
        XCTAssertEqual(store.queueDepth, 2, "the pending and the inflight row both still owe the server")
    }

    func test_G09_partialAckRowsSurviveTheDeadPrune() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        for index in 0..<3 {
            try store.enqueue(.insert(makeRecord(index)), now: t0)
        }
        let server = FakeServer()
        server.ackMode = .firstOnly
        let engine = SyncEngine(userID: "user-1", store: store, transport: server)

        let report = try engine.drain(now: t0.addingTimeInterval(10))
        XCTAssertEqual(report.accepted, 1)
        XCTAssertEqual(store.queueDepth, 2, "the two rows the server did not name stay pending")

        _ = try store.pruneDead(now: t0.addingTimeInterval(OutboxStore.deadRetention * 3))
        XCTAssertEqual(store.queueDepth, 2, "cleanup of dead rows must not reach the unconfirmed ones")
        XCTAssertEqual(store.deadCount, 0)
    }

    func test_G09_drainRunsTheBoundedCleanupSoTheFileCannotGrowForever() throws {
        let dir = try TempDirectory()
        let store = try makeStore(dir)
        for index in 0..<5 {
            try store.enqueue(.insert(makeRecord(index)), now: t0.addingTimeInterval(Double(index)))
        }
        // Every row refused permanently, thirty-one days before the next pass.
        try killEveryRow(store, at: t0.addingTimeInterval(10))
        XCTAssertEqual(store.deadCount, 5)

        // One pending row, so the drain has work and reaches the cleanup.
        let later = t0.addingTimeInterval(OutboxStore.deadRetention + 3600)
        try store.enqueue(.insert(makeRecord(99)), now: later)

        let engine = SyncEngine(userID: "user-1", store: store, transport: FakeServer())
        _ = try engine.drain(now: later.addingTimeInterval(10))

        XCTAssertEqual(store.deadCount, 0, "the cleanup is wired into the drain, not only available to a caller")
        XCTAssertEqual(store.ackedCount, 1)
    }

    // MARK: - G-10: background delivery is reported per type

    func test_G10_nothingAskedYetIsUnknown() {
        let report = BackgroundDeliveryReport.unknown
        XCTAssertEqual(report.state, .unknown)
        XCTAssertEqual(report.asked, 0)
        XCTAssertTrue(report.refusedTypes.isEmpty)
        XCTAssertEqual(report.label, BackgroundDeliveryState.unknown.label)
    }

    func test_G10_allTypesEnabledIsEnabled() {
        let report = BackgroundDeliveryReport(outcomes: [
            "heart_rate": .init(enabled: true),
            "sleep_analysis": .init(enabled: true),
        ])
        XCTAssertEqual(report.state, .enabled)
        XCTAssertEqual(report.asked, 2)
        XCTAssertTrue(report.label.contains("2 of 2"))
        XCTAssertTrue(report.refusedTypes.isEmpty)
    }

    func test_G10_oneRefusedTypeIsNamedInsteadOfOneFlagForAll() {
        let report = BackgroundDeliveryReport(outcomes: [
            "heart_rate": .init(enabled: true),
            "sleep_analysis": .init(enabled: false),
            "workout": .init(enabled: true),
        ])
        XCTAssertEqual(report.state, .disabled)
        XCTAssertEqual(report.refusedTypes, ["sleep_analysis"],
                       "the type that refused is the answer; a single boolean was the gap")
        XCTAssertEqual(report.enabledTypes, ["heart_rate", "workout"])
        XCTAssertTrue(report.label.contains("sleep_analysis"))
        XCTAssertTrue(report.label.contains("1 of 3"))
    }

    func test_G10_refusalsAreSortedSoScreenAndTestAgree() {
        let report = BackgroundDeliveryReport(outcomes: [
            "workout": .init(enabled: false),
            "active_energy": .init(enabled: false),
            "heart_rate": .init(enabled: true),
        ])
        XCTAssertEqual(report.refusedTypes, ["active_energy", "workout"])
    }

    func test_G10_healthKitsOwnErrorIsRepeatedAndNeverInvented() {
        let withError = BackgroundDeliveryReport(outcomes: [
            "heart_rate": .init(enabled: false, error: "Authorization denied"),
        ])
        XCTAssertTrue(withError.label.contains("Authorization denied"))
        XCTAssertTrue(withError.label.contains("heart_rate"))

        let withoutError = BackgroundDeliveryReport(outcomes: [
            "heart_rate": .init(enabled: false, error: nil),
        ])
        XCTAssertFalse(withoutError.label.contains("HealthKit:"),
                       "false carries no cause, and the report must not manufacture one")
    }

    // MARK: - G-04: a local credential fault is not a server verdict

    func test_G04_credentialUnavailableIsNeitherSuccessNorA401() {
        let state = ConnectionState.credentialUnavailable("Keychain: interaction not allowed (-25308)")
        XCTAssertFalse(state.isSuccess)
        XCTAssertTrue(state.label.hasPrefix("token unavailable"))
        XCTAssertNotEqual(state.label, ConnectionState.httpError(401).label,
                          "a local Keychain fault and a rejected credential are fixed by different actions")
    }

    func test_G04_credentialFaultProducesOneStateAndOneText() {
        let error = NSError(domain: "Keychain", code: -25308,
                            userInfo: [NSLocalizedDescriptionKey: "interaction not allowed"])
        let fault = ConnectionState.credentialFault(error)
        XCTAssertEqual(fault.state, ConnectionState.credentialUnavailable("\(error)"))
        XCTAssertEqual(fault.message, fault.state.label,
                       "state and its text come from one source; touching one line cannot split them")
        XCTAssertFalse(fault.state.isSuccess)
    }

    func test_G04_connectionStateFromHttpResponse() {
        XCTAssertEqual(ConnectionState.from(statusCode: 200), .ok(200))
        XCTAssertEqual(ConnectionState.from(statusCode: 401), .httpError(401))
        XCTAssertEqual(ConnectionState.from(statusCode: 200).label, "ok (200)")
    }

    // MARK: - G-11: diagnostics export to a file, without secrets

    func test_G11_fileNameCarriesAUtcTimestamp() {
        let name = DiagnosticsReport.fileName(now: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(name.hasPrefix("healthcollector-diagnostics-"))
        XCTAssertTrue(name.hasSuffix(".txt"))
        XCTAssertEqual(name, "healthcollector-diagnostics-20270115-080000.txt")
    }

    func test_G11_writeProducesAFileWithHeaderAndBody() throws {
        let dir = try TempDirectory()
        let body = "queue_depth=3\ndead_letter=0\nlast_error=none"
        let url = try DiagnosticsReport.write(body, to: try dir.child("diag"), now: t0)

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("HEALTH COLLECTOR DIAGNOSTICS"),
                      "a forwarded file must say what it is before any number")
        XCTAssertTrue(text.contains("queue_depth=3"))
        XCTAssertTrue(text.contains("Not contained: the server token"))
    }

    func test_G11_writeOverwritesRatherThanAppends() throws {
        let dir = try TempDirectory()
        let folder = try dir.child("diag")
        _ = try DiagnosticsReport.write("first=1", to: folder, now: t0)
        let url = try DiagnosticsReport.write("second=2", to: folder, now: t0)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(text.contains("first=1"))
        XCTAssertTrue(text.contains("second=2"))
    }

    func test_G11_bearerTokensAndCredentialValuesAreRedacted() {
        let text = """
        authorization: Bearer abc123secret
        token=abc123secret
        api_key: abc123secret
        password=abc123secret
        """
        let out = DiagnosticsReport.redacted(text)
        XCTAssertFalse(out.contains("abc123secret"), "a diagnostic file pasted into a chat is how a token leaks")
        XCTAssertEqual(out.components(separatedBy: "<redacted>").count - 1, 4)
    }

    func test_G11_statesAreNotMistakenForSecrets() {
        let text = """
        token_state=present
        token_state=absent
        token_state=unavailable
        server_host=https://health.example.org
        """
        XCTAssertEqual(DiagnosticsReport.redacted(text), text,
                       "redacting the Keychain state would remove the one fact the report exists to carry")
    }

    func test_G11_secretNestedInsideAnErrorTextIsRedactedToo() {
        let out = DiagnosticsReport.redacted("last_error=HTTP 401: token=abc123secret expired")
        XCTAssertFalse(out.contains("abc123secret"))
        XCTAssertTrue(out.hasPrefix("last_error=HTTP"))
    }

    func test_G11_harmlessDiagnosticLinesAreLeftAlone() {
        // The redactor must not mangle the report it is protecting: counts,
        // timestamps and state words travel unchanged, or the exported file stops
        // answering the question it exists for.
        let text = "queue_depth=0\nlast_error=none\nbody="
        XCTAssertEqual(DiagnosticsReport.redacted(text), text)
    }
}
