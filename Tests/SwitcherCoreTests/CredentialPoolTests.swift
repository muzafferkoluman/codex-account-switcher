import Foundation
import Testing
@testable import SwitcherCore

struct CredentialPoolTests {
    private static func makeProfile(_ label: String) -> AccountProfile {
        AccountProfile(
            id: UUID(),
            provider: .codex,
            displayName: label,
            email: "\(label.lowercased())@example.test",
            accountID: "acct-\(label.lowercased())",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    @Test func fillFirstPicksFirstEligibleAccountInOrder() {
        let a = Self.makeProfile("A")
        let b = Self.makeProfile("B")
        let c = Self.makeProfile("C")
        let pool = CredentialPoolConfig(enabled: true, strategy: .fillFirst)
        let now = Date(timeIntervalSince1970: 1_700_000_100)

        let next = pool.nextCandidate(
            accounts: [a, b, c],
            activeID: a.id,
            usages: [:],
            window: .fiveHour,
            revertedIDs: [],
            at: now
        )
        #expect(next?.id == b.id)

        var withCooldown = pool
        withCooldown.setCooldown(until: now.addingTimeInterval(600), reason: .manual, for: b.id)
        let afterCooldown = withCooldown.nextCandidate(
            accounts: [a, b, c],
            activeID: a.id,
            usages: [:],
            window: .fiveHour,
            revertedIDs: [],
            at: now
        )
        #expect(afterCooldown?.id == c.id)
    }

    @Test func roundRobinWrapsAroundActiveAccount() {
        let a = Self.makeProfile("A")
        let b = Self.makeProfile("B")
        let c = Self.makeProfile("C")
        var pool = CredentialPoolConfig(enabled: true, strategy: .roundRobin)
        let now = Date(timeIntervalSince1970: 1_700_000_100)

        let fromB = pool.nextCandidate(accounts: [a, b, c], activeID: b.id, usages: [:], window: .weekly, revertedIDs: [], at: now)
        #expect(fromB?.id == c.id)

        let fromC = pool.nextCandidate(accounts: [a, b, c], activeID: c.id, usages: [:], window: .weekly, revertedIDs: [], at: now)
        #expect(fromC?.id == a.id)

        pool.setDisabled(true, for: a.id)
        let skipDisabled = pool.nextCandidate(accounts: [a, b, c], activeID: c.id, usages: [:], window: .weekly, revertedIDs: [], at: now)
        #expect(skipDisabled?.id == b.id)
    }

    @Test func mostRemainingPicksHighestQuotaForActiveWindow() {
        let a = Self.makeProfile("A")
        let b = Self.makeProfile("B")
        let c = Self.makeProfile("C")
        let pool = CredentialPoolConfig(enabled: true, strategy: .mostRemaining)
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let usages: [UUID: WeeklyUsage] = [
            b.id: WeeklyUsage(remainingPercent: 80, fiveHourRemainingPercent: 25),
            c.id: WeeklyUsage(remainingPercent: 40, fiveHourRemainingPercent: 90),
        ]

        let fiveHourPick = pool.nextCandidate(accounts: [a, b, c], activeID: a.id, usages: usages, window: .fiveHour, revertedIDs: [], at: now)
        #expect(fiveHourPick?.id == c.id)

        let weeklyPick = pool.nextCandidate(accounts: [a, b, c], activeID: a.id, usages: usages, window: .weekly, revertedIDs: [], at: now)
        #expect(weeklyPick?.id == b.id)
    }

    @Test func soonestResetPrefersExpiringNonExhaustedQuota() {
        let a = Self.makeProfile("A")
        let b = Self.makeProfile("B")
        let c = Self.makeProfile("C")
        let d = Self.makeProfile("D")
        let pool = CredentialPoolConfig(enabled: true, strategy: .soonestReset, autoCooldownThreshold: nil)
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let usages: [UUID: WeeklyUsage] = [
            b.id: WeeklyUsage(remainingPercent: 50, resetsAt: now.addingTimeInterval(7_200)),
            c.id: WeeklyUsage(remainingPercent: 30, resetsAt: now.addingTimeInterval(1_800)),
            d.id: WeeklyUsage(remainingPercent: 0, resetsAt: now.addingTimeInterval(300)),
        ]

        let pick = pool.nextCandidate(accounts: [a, b, c, d], activeID: a.id, usages: usages, window: .weekly, revertedIDs: [], at: now)
        #expect(pick?.id == c.id)
    }

    @Test func autoCooldownMarksExhaustedAccountsAndRecoversOnQuotaReset() {
        let a = Self.makeProfile("A")
        var pool = CredentialPoolConfig(enabled: true, strategy: .fillFirst, autoCooldownThreshold: 5)
        let now = Date(timeIntervalSince1970: 1_700_000_100)
        let reset = now.addingTimeInterval(3_600)

        let didCool = pool.observeUsage(
            accountID: a.id,
            usage: WeeklyUsage(remainingPercent: 60, fiveHourRemainingPercent: 0, fiveHourResetsAt: reset),
            window: .fiveHour,
            at: now
        )
        #expect(didCool)
        #expect(pool.entry(for: a.id).cooldownReason == .fiveHourExhausted)
        #expect(pool.entry(for: a.id).cooldownUntil == reset)
        #expect(!pool.isEligible(id: a.id, revertedIDs: [], at: now))

        // Recovering above threshold clears automatic cooldowns.
        let didRecover = pool.observeUsage(
            accountID: a.id,
            usage: WeeklyUsage(remainingPercent: 80, fiveHourRemainingPercent: 100, fiveHourResetsAt: reset.addingTimeInterval(18_000)),
            window: .fiveHour,
            at: now.addingTimeInterval(60)
        )
        #expect(didRecover)
        #expect(pool.isEligible(id: a.id, revertedIDs: [], at: now.addingTimeInterval(60)))

        // Manual cooldowns are never cleared automatically by usage refreshes.
        pool.setCooldown(until: now.addingTimeInterval(7_200), reason: .manual, for: a.id)
        let clearedManual = pool.observeUsage(
            accountID: a.id,
            usage: WeeklyUsage(remainingPercent: 100, fiveHourRemainingPercent: 100),
            window: .fiveHour,
            at: now.addingTimeInterval(120)
        )
        #expect(!clearedManual)
        #expect(!pool.isEligible(id: a.id, revertedIDs: [], at: now.addingTimeInterval(120)))
    }

    @Test func revertedAndAntigravityAccountsAreExcludedFromCodexPool() {
        let a = Self.makeProfile("A")
        let b = Self.makeProfile("B")
        let ag = AccountProfile(id: UUID(), provider: .antigravity, displayName: "AG", email: "ag@example.test", accountID: "ag-1", createdAt: Date())
        let pool = CredentialPoolConfig(enabled: true, strategy: .fillFirst)
        let now = Date(timeIntervalSince1970: 1_700_000_100)

        let next = pool.nextCandidate(
            accounts: [a, b, ag],
            activeID: a.id,
            usages: [:],
            window: .fiveHour,
            revertedIDs: [b.id],
            provider: .codex,
            at: now
        )
        #expect(next == nil)
    }

    @Test func poolConfigRoundTripsAsPlainJSONObject() throws {
        let a = Self.makeProfile("A")
        var pool = CredentialPoolConfig(enabled: true, strategy: .roundRobin, autoCooldownThreshold: 2)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        pool.setCooldown(until: now.addingTimeInterval(3_600), reason: .manual, for: a.id)
        pool.recordRotation(for: a.id, at: now)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(pool)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["entries"] is [String: Any])

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(CredentialPoolConfig.self, from: data)
        #expect(decoded == pool)
    }

    @MainActor
    @Test func controllerPersistsPoolAndRotatesBetweenSavedAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-pool-test-\(UUID())")
        let active = root.appendingPathComponent("active")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)

        let store = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        let client = PoolMockClient()
        let model = AccountController(
            store: store,
            codex: client,
            switchService: SwitchService(desktop: NoopDesktop(), store: store, codex: client)
        )

        try TestAuthFixture.authJSON(
            accountID: "demo-account",
            email: "demo@example.test",
            accessToken: "fixture-token-1"
        ).write(to: active.appendingPathComponent("auth.json"))

        await model.start()
        let first = try #require(model.activeAccountID)

        let secondID = UUID()
        let secondProfile = AccountProfile(
            id: secondID,
            provider: .codex,
            displayName: "Second",
            email: "second@example.test",
            accountID: "account-second",
            createdAt: Date()
        )
        let secondHome = try await store.createProfileDirectory(id: secondID)
        try TestAuthFixture.authJSON(
            accountID: "account-second",
            email: "second@example.test",
            accessToken: "fixture-token-2"
        ).write(to: secondHome.appendingPathComponent("auth.json"))
        try await store.addProfile(secondProfile)

        await model.registerCurrentAccount()
        await model.waitForWeeklyUsageRefresh()

        await model.setPoolEnabled(true)
        await model.setPoolStrategy(.roundRobin)
        try await model.setPoolAutoCooldownThreshold(5)

        let snapBefore = model.snapshot(includeStrings: false)
        #expect(snapBefore.pool.enabled == true)
        #expect(snapBefore.pool.strategy == .roundRobin)
        #expect(snapBefore.pool.autoCooldownThreshold == 5)
        #expect(snapBefore.pool.nextAccountID == secondID)
        #expect(snapBefore.pool.healthyCount == 2)

        // Disable the only other account and verify switching does not strand or cool down active account.
        await model.setAccountPoolDisabled(id: secondID, disabled: true)
        await model.switchToNextPoolAccount(cooldownActiveMinutes: 60)
        #expect(model.activeAccountID == first)
        #expect(model.visibleError != nil)
        #expect(model.poolConfig.entry(for: first).cooldownUntil == nil)

        // Re-enable and rotate cleanly, putting the previous account on cooldown.
        model.dismissError()
        await model.setAccountPoolDisabled(id: secondID, disabled: false)
        await model.switchToNextPoolAccount(cooldownActiveMinutes: 60)
        await model.waitForWeeklyUsageRefresh()
        #expect(model.activeAccountID == secondID)
        #expect(model.poolConfig.entry(for: secondID).rotationCount == 1)
        #expect(model.poolConfig.entry(for: first).cooldownReason == .manual)

        let reopened = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        let persisted = try await reopened.loadPoolConfig()
        #expect(persisted.enabled == true)
        #expect(persisted.strategy == .roundRobin)
        #expect(persisted.autoCooldownThreshold == 5)
        #expect(persisted.entry(for: secondID).rotationCount == 1)
        #expect(persisted.entry(for: first).cooldownReason == .manual)
    }
}

private actor PoolMockClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let authURL = profileHome.appendingPathComponent("auth.json")
        if let identity = try? CredentialIdentity.read(from: profileHome) {
            return identity
        }
        if FileManager.default.fileExists(atPath: authURL.path) {
            let bytes = try Data(contentsOf: authURL)
            if let identity = try ParsedCredential.decode(bytes).localIdentity {
                return identity
            }
        }
        return AccountIdentity(accountID: "demo-account", email: "demo@example.test")
    }

    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        WeeklyUsage(
            remainingPercent: 80,
            resetsAt: Date(timeIntervalSince1970: 2_000_000_000),
            fiveHourRemainingPercent: 75,
            fiveHourResetsAt: Date(timeIntervalSince1970: 1_900_000_000)
        )
    }

    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .noCredit
    }

    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Fixture login is disabled.")
    }
}
