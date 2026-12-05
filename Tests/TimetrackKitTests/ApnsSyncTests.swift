import Foundation
import Fluent
import XCTVapor
@testable import TimetrackKit

// P14b: automatic silent sync push after data changes (debounce, exclusion, settings, isolation).

private let tokenA = String(repeating: "ab12", count: 16)
private let tokenB = String(repeating: "cd34", count: 16)
private let tokenC = String(repeating: "ef56", count: 16)
private let fast = ApnsSyncCoordinator.Timing(debounce: 0.05, minInterval: 0.4)
// Bursts must stay inside the debounce window even when every request is slow (saturated machine, validation 1047f11 on 05.12.2026).
private let burst = ApnsSyncCoordinator.Timing(debounce: 1.0, minInterval: 3.0)
private let bundle = "com.example.timetrack"

extension AuthTests {
    private func device(_ app: Application, _ context: AuthContext, _ token: String) async throws -> String {
        let body: [String: Any] = ["token": token, "platform": "ios", "environment": "sandbox", "appBundleId": bundle]
        let response = try await api(app, context, .POST, "me/push-devices", body, .created)
        return try XCTUnwrap(object(response)["id"] as? String)
    }
    private func syncEnvironment() -> [String: String] {
        ["APNS_PRIVATE_KEY": P256.Signing.PrivateKey().pemRepresentation, "APNS_KEY_ID": "ABC123DEFG", "APNS_TEAM_ID": "ABCDE12345",
         "APNS_BUNDLE_IDS": bundle, "NOTIFICATIONS_ENABLED": "false"]
    }
    private func syncCount(_ transport: FakeApnsTransport) -> Int {
        transport.requests.filter { $0.pushType == "background" }.count
    }
    /// The middleware notifies the coordinator from a detached task, so `idle()` right after a request can return before the change
    /// was even recorded. Waits (bounded) until `count` hints were sent; the caller asserts the exact number afterwards.
    private func settle(_ coordinator: ApnsSyncCoordinator?, _ transport: FakeApnsTransport, count: Int, seconds: Double = 15) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            await coordinator?.idle()
            if syncCount(transport) >= count { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        } while Date() < deadline
    }
    /// For "nothing is sent": gives a detached notify the chance to arrive, then waits for anything it started.
    private func quiet(_ coordinator: ApnsSyncCoordinator?) async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
        await coordinator?.idle()
    }
    private func change(_ app: Application, _ context: AuthContext, origin: String? = nil) async throws {
        let extra: HTTPHeaders = origin.map { ["X-Timetrack-Device": $0] } ?? [:]
        _ = try await timeRequest(app, context, .POST, "places", placeBody(), status: .created, extra: extra)
    }

    func testChangeSendsCoalescedSyncHintAndExcludesOriginDevice() async throws {
        try await apnsApp(env: syncEnvironment(), syncTiming: burst) { app, auth, runtime, transport in
            let (a, _) = try await registered(auth, db: app.db)
            let phone = try await device(app, a, tokenA)
            _ = try await device(app, a, tokenB)
            let coordinator = try XCTUnwrap(runtime.syncCoordinator)
            // Burst of changes from the phone: one hint, only to the other device.
            for _ in 0..<5 { try await change(app, a, origin: phone) }
            XCTAssertEqual(syncCount(transport), 0, "sent off the request path, after the debounce")
            try await settle(coordinator, transport, count: 1)
            XCTAssertEqual(syncCount(transport), 1)
            XCTAssertEqual(transport.requests.last?.deviceToken, tokenB)
            // Second burst inside the minimum interval is delayed, not dropped and not sent twice.
            for _ in 0..<3 { try await change(app, a, origin: phone) }
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(syncCount(transport), 1, "minimum interval holds the next hint back")
            try await settle(coordinator, transport, count: 2)
            XCTAssertEqual(syncCount(transport), 2)
            // A change without a device header (web client) reaches every device; mixed origins exclude nobody.
            try await change(app, a)
            try await settle(coordinator, transport, count: 4)
            XCTAssertEqual(Set(transport.requests.suffix(2).map(\.deviceToken)), [tokenA, tokenB])
            // Read requests and failed writes do not trigger anything.
            let before = syncCount(transport)
            _ = try await timeRequest(app, a, .GET, "places")
            _ = try await timeRequest(app, a, .POST, "places", ["name": ""], status: .badRequest)
            try await quiet(coordinator)
            XCTAssertEqual(syncCount(transport), before)
        }
    }

    func testSyncHintDisabledWhenUnconfiguredOrPushSwitchedOff() async throws {
        try await apnsApp(env: ["NOTIFICATIONS_ENABLED": "false"], syncTiming: fast) { app, auth, runtime, transport in
            let (a, _) = try await registered(auth, db: app.db)
            XCTAssertNil(runtime.syncCoordinator)
            try await change(app, a)
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertTrue(transport.requests.isEmpty)
        }
        try await apnsApp(env: syncEnvironment(), syncTiming: fast) { app, auth, runtime, transport in
            let (a, _) = try await registered(auth, db: app.db)
            _ = try await device(app, a, tokenA)
            var settings = NotificationSettingsDTO.defaults
            for key in settings.categories.keys { settings.categories[key]?.push = false }
            _ = try await runtime.service.putSettings(try a.account.requireID(), settings, on: app.db)
            try await change(app, a)
            try await quiet(runtime.syncCoordinator)
            XCTAssertEqual(syncCount(transport), 0)
            settings.categories["running_timer"]?.push = true
            _ = try await runtime.service.putSettings(try a.account.requireID(), settings, on: app.db)
            try await change(app, a)
            try await settle(runtime.syncCoordinator, transport, count: 1)
            XCTAssertEqual(syncCount(transport), 1)
        }
    }

    func testSyncHintAccountIsolationAndForeignOriginHeader() async throws {
        try await apnsApp(env: syncEnvironment(), syncTiming: fast) { app, auth, runtime, transport in
            let (a, _) = try await registered(auth, db: app.db)
            let (b, _) = try await registered(auth, db: app.db, handle: "second", admin: a)
            _ = try await device(app, a, tokenA)
            let foreign = try await device(app, b, tokenB)
            let coordinator = try XCTUnwrap(runtime.syncCoordinator)
            try await change(app, a)
            try await settle(coordinator, transport, count: 1)
            XCTAssertEqual(transport.requests.map(\.deviceToken), [tokenA], "only the changing account's devices are notified")
            // A device id of another account as origin excludes nothing of ours.
            try await Task.sleep(nanoseconds: 450_000_000)
            try await change(app, a, origin: foreign)
            try await settle(coordinator, transport, count: 2)
            XCTAssertEqual(transport.requests.map(\.deviceToken), [tokenA, tokenA])
            // Garbage in the header is ignored.
            try await Task.sleep(nanoseconds: 450_000_000)
            try await change(app, a, origin: "not-a-uuid")
            try await settle(coordinator, transport, count: 3)
            XCTAssertEqual(syncCount(transport), 3)
            _ = tokenC
        }
    }

    func testSyncCoordinatorDebounceAndErrorLogging() async throws {
        let sent = Locked<[(UUID, UUID?)]>([])
        // Debounce far above the 50 ms gaps below: on a saturated machine a 50 ms sleep can take well over 100 ms (validation 04.12.2026).
        let coordinator = ApnsSyncCoordinator(timing: .init(debounce: 1.0, minInterval: 0.3), logger: Logger(label: "test")) { account, excluded in
            sent.withLock { $0.append((account, excluded)) }
        }
        let one = UUID(), two = UUID(), phone = UUID()
        // Continuous changes keep postponing the hint (debounce restarts).
        for _ in 0..<4 { await coordinator.notify(account: one, origin: phone); try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(sent.withLock { $0.count }, 0)
        await coordinator.notify(account: two, origin: nil)
        await coordinator.idle()
        let result = sent.withLock { $0 }
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.first { $0.0 == one }?.1, phone)
        XCTAssertNil(result.first { $0.0 == two }?.1)
        // A failing send neither crashes nor blocks later hints.
        struct Boom: Error {}
        let failing = ApnsSyncCoordinator(timing: .init(debounce: 0.01, minInterval: 0.01), logger: Logger(label: "test")) { _, _ in throw Boom() }
        await failing.notify(account: one, origin: nil); await failing.idle()
        await failing.notify(account: one, origin: nil); await failing.idle()
        await failing.stop()
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}
