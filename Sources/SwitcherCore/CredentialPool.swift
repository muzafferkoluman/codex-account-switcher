import Foundation

// Hermes-inspired local credential pool state and selection logic for Codex accounts.
// Only manages profile scheduling and cooldown metadata; never stores credentials or tokens.

public enum PoolStrategy: String, Codable, CaseIterable, Identifiable, Sendable {
    case fillFirst
    case roundRobin
    case mostRemaining
    case soonestReset

    public var id: String { rawValue }
}

public enum PoolCooldownReason: String, Codable, Equatable, Sendable {
    case manual
    case fiveHourExhausted
    case weeklyExhausted
    case workspaceReverted

    public var isAutomaticUsageCooldown: Bool {
        switch self {
        case .fiveHourExhausted, .weeklyExhausted: true
        case .manual, .workspaceReverted: false
        }
    }
}

public struct PoolEntryState: Codable, Equatable, Sendable {
    public var disabled: Bool
    public var cooldownUntil: Date?
    public var cooldownReason: PoolCooldownReason?
    public var rotationCount: Int
    public var lastRotatedAt: Date?

    public static let empty = PoolEntryState()

    public init(
        disabled: Bool = false,
        cooldownUntil: Date? = nil,
        cooldownReason: PoolCooldownReason? = nil,
        rotationCount: Int = 0,
        lastRotatedAt: Date? = nil
    ) {
        self.disabled = disabled
        self.cooldownUntil = cooldownUntil
        self.cooldownReason = cooldownReason
        self.rotationCount = rotationCount
        self.lastRotatedAt = lastRotatedAt
    }

    public func isInCooldown(at now: Date) -> Bool {
        guard let cooldownUntil else { return false }
        return cooldownUntil > now
    }

    public var isDefault: Bool {
        !disabled && cooldownUntil == nil && cooldownReason == nil && rotationCount == 0 && lastRotatedAt == nil
    }
}

public struct CredentialPoolConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var strategy: PoolStrategy
    /// Automatically cool down Codex accounts whose active quota window drops to or below this percent.
    /// `nil` disables automatic usage-based cooldowns.
    public var autoCooldownThreshold: Int?
    /// Keyed by uppercase `UUID.uuidString` so JSON stays a plain object across Swift and C#.
    public var entries: [String: PoolEntryState]

    public static let autoCooldownThresholdRange = 0...50
    public static let fallbackCooldownDuration: TimeInterval = 15 * 60
    public static let `default` = CredentialPoolConfig()

    public init(
        enabled: Bool = false,
        strategy: PoolStrategy = .fillFirst,
        autoCooldownThreshold: Int? = 0,
        entries: [String: PoolEntryState] = [:]
    ) {
        self.enabled = enabled
        self.strategy = strategy
        self.autoCooldownThreshold = autoCooldownThreshold
        self.entries = entries
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        strategy = try container.decodeIfPresent(PoolStrategy.self, forKey: .strategy) ?? .fillFirst
        autoCooldownThreshold = try container.decodeIfPresent(Int.self, forKey: .autoCooldownThreshold)
        if let autoCooldownThreshold, !Self.autoCooldownThresholdRange.contains(autoCooldownThreshold) {
            throw DecodingError.dataCorruptedError(
                forKey: .autoCooldownThreshold,
                in: container,
                debugDescription: "Pool auto cooldown threshold must be between 0 and 50."
            )
        }
        entries = try container.decodeIfPresent([String: PoolEntryState].self, forKey: .entries) ?? [:]
    }

    private static func key(for id: UUID) -> String {
        id.uuidString
    }

    public func entry(for id: UUID) -> PoolEntryState {
        entries[Self.key(for: id)] ?? .empty
    }

    public mutating func setEntry(_ state: PoolEntryState, for id: UUID) {
        let k = Self.key(for: id)
        if state.isDefault {
            entries.removeValue(forKey: k)
        } else {
            entries[k] = state
        }
    }

    @discardableResult
    public mutating func pruneExpiredCooldowns(at now: Date) -> Bool {
        var changed = false
        for (k, var state) in entries {
            if let until = state.cooldownUntil, until <= now {
                state.cooldownUntil = nil
                state.cooldownReason = nil
                if state.isDefault {
                    entries.removeValue(forKey: k)
                } else {
                    entries[k] = state
                }
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    public mutating func pruneRemovedAccounts(validIDs: Set<UUID>) -> Bool {
        let validKeys = Set(validIDs.map(Self.key(for:)))
        let before = entries.count
        entries = entries.filter { validKeys.contains($0.key) }
        return entries.count != before
    }

    public mutating func setDisabled(_ disabled: Bool, for id: UUID) {
        var state = entry(for: id)
        state.disabled = disabled
        setEntry(state, for: id)
    }

    public mutating func setCooldown(until: Date, reason: PoolCooldownReason, for id: UUID) {
        var state = entry(for: id)
        state.cooldownUntil = until
        state.cooldownReason = reason
        setEntry(state, for: id)
    }

    public mutating func clearCooldown(for id: UUID) {
        var state = entry(for: id)
        state.cooldownUntil = nil
        state.cooldownReason = nil
        setEntry(state, for: id)
    }

    public mutating func recordRotation(for id: UUID, at now: Date) {
        var state = entry(for: id)
        state.rotationCount += 1
        state.lastRotatedAt = now
        setEntry(state, for: id)
    }

    @discardableResult
    public mutating func observeUsage(
        accountID: UUID,
        usage: WeeklyUsage,
        window: StatusBarUsageWindow,
        at now: Date
    ) -> Bool {
        guard enabled, let threshold = autoCooldownThreshold else { return false }
        let reading = Self.quotaReading(for: usage, window: window)
        var state = entry(for: accountID)
        var changed = false

        if reading.percent <= threshold {
            let reason: PoolCooldownReason = reading.window == .fiveHour ? .fiveHourExhausted : .weeklyExhausted
            let proposedUntil: Date
            if let resetsAt = reading.resetsAt, resetsAt > now {
                proposedUntil = resetsAt
            } else {
                proposedUntil = now.addingTimeInterval(Self.fallbackCooldownDuration)
            }
            // Do not shorten an existing active manual cooldown, and avoid rewriting identical auto deadlines.
            if state.cooldownReason == .manual && state.isInCooldown(at: now) {
                return false
            }
            let sameAutoReason = state.cooldownReason == reason
            let isMaterialUpdate: Bool
            if let existing = state.cooldownUntil, existing > now, sameAutoReason {
                isMaterialUpdate = abs(existing.timeIntervalSince(proposedUntil)) >= 60
            } else {
                isMaterialUpdate = true
            }
            if isMaterialUpdate {
                state.cooldownUntil = proposedUntil
                state.cooldownReason = reason
                setEntry(state, for: accountID)
                changed = true
            }
        } else if let reason = state.cooldownReason, reason.isAutomaticUsageCooldown {
            // Quota recovered above threshold (e.g. reset credit consumed or window rolled over).
            state.cooldownUntil = nil
            state.cooldownReason = nil
            setEntry(state, for: accountID)
            changed = true
        }

        return changed
    }

    public func isEligible(id: UUID, revertedIDs: Set<UUID>, at now: Date) -> Bool {
        guard !revertedIDs.contains(id) else { return false }
        let state = entry(for: id)
        return !state.disabled && !state.isInCooldown(at: now)
    }

    public func nextCandidate(
        accounts: [AccountProfile],
        activeID: UUID?,
        usages: [UUID: WeeklyUsage],
        window: StatusBarUsageWindow,
        revertedIDs: Set<UUID>,
        provider: AccountProvider = .codex,
        at now: Date = Date()
    ) -> AccountProfile? {
        let providerAccounts = accounts.filter { $0.provider == provider }
        let candidates = providerAccounts.filter { account in
            account.id != activeID && isEligible(id: account.id, revertedIDs: revertedIDs, at: now)
        }
        guard !candidates.isEmpty else { return nil }

        switch strategy {
        case .fillFirst:
            return candidates.first

        case .roundRobin:
            guard let activeID,
                  let activeIndex = providerAccounts.firstIndex(where: { $0.id == activeID }) else {
                return candidates.first
            }
            let total = providerAccounts.count
            for offset in 1..<total {
                let candidate = providerAccounts[(activeIndex + offset) % total]
                if isEligible(id: candidate.id, revertedIDs: revertedIDs, at: now) {
                    return candidate
                }
            }
            return nil

        case .mostRemaining:
            return candidates.enumerated().max { lhs, rhs in
                let lp = usages[lhs.element.id].map { Self.quotaReading(for: $0, window: window).percent } ?? -1
                let rp = usages[rhs.element.id].map { Self.quotaReading(for: $0, window: window).percent } ?? -1
                if lp != rp { return lp < rp }
                // Stable tie-break: earlier list order wins.
                return lhs.offset > rhs.offset
            }?.element

        case .soonestReset:
            return candidates.enumerated().min { lhs, rhs in
                let lReading = usages[lhs.element.id].map { Self.quotaReading(for: $0, window: window) }
                let rReading = usages[rhs.element.id].map { Self.quotaReading(for: $0, window: window) }
                let lExhausted = (lReading?.percent ?? 1) <= 0
                let rExhausted = (rReading?.percent ?? 1) <= 0
                if lExhausted != rExhausted { return !lExhausted }
                let lReset = lReading?.resetsAt.flatMap { $0 > now ? $0 : nil }
                let rReset = rReading?.resetsAt.flatMap { $0 > now ? $0 : nil }
                switch (lReset, rReset) {
                case let (l?, r?) where l != r:
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    let lp = lReading?.percent ?? -1
                    let rp = rReading?.percent ?? -1
                    if lp != rp { return lp > rp }
                    return lhs.offset < rhs.offset
                }
            }?.element
        }
    }

    public func makeSnapshot(
        accounts: [AccountProfile],
        activeID: UUID?,
        usages: [UUID: WeeklyUsage],
        window: StatusBarUsageWindow,
        revertedIDs: Set<UUID>,
        at now: Date = Date()
    ) -> PoolSnapshot {
        let codexAccounts = accounts.filter { $0.provider == .codex }
        var healthy = 0
        var cooldown = 0
        var disabled = 0
        for account in codexAccounts {
            let state = entry(for: account.id)
            if state.disabled {
                disabled += 1
            } else if revertedIDs.contains(account.id) || state.isInCooldown(at: now) {
                cooldown += 1
            } else {
                healthy += 1
            }
        }
        let next = nextCandidate(
            accounts: accounts,
            activeID: activeID,
            usages: usages,
            window: window,
            revertedIDs: revertedIDs,
            provider: .codex,
            at: now
        )
        return PoolSnapshot(
            enabled: enabled,
            strategy: strategy,
            autoCooldownThreshold: autoCooldownThreshold,
            nextAccountID: next?.id,
            healthyCount: healthy,
            cooldownCount: cooldown,
            disabledCount: disabled
        )
    }

    public static func quotaReading(
        for usage: WeeklyUsage,
        window: StatusBarUsageWindow
    ) -> (window: StatusBarUsageWindow, percent: Int, resetsAt: Date?) {
        if window == .fiveHour, let percent = usage.fiveHourRemainingPercent {
            return (.fiveHour, percent, usage.fiveHourResetsAt)
        }
        return (.weekly, usage.remainingPercent, usage.resetsAt)
    }
}

public struct PoolEntrySnapshot: Encodable, Equatable, Sendable {
    public let disabled: Bool
    public let cooldownUntil: Date?
    public let cooldownReason: PoolCooldownReason?
    public let rotationCount: Int
    public let lastRotatedAt: Date?

    public init(state: PoolEntryState, at now: Date) {
        self.disabled = state.disabled
        if let until = state.cooldownUntil, until > now {
            self.cooldownUntil = until
            self.cooldownReason = state.cooldownReason
        } else {
            self.cooldownUntil = nil
            self.cooldownReason = nil
        }
        self.rotationCount = state.rotationCount
        self.lastRotatedAt = state.lastRotatedAt
    }
}

public struct PoolSnapshot: Encodable, Equatable, Sendable {
    public let enabled: Bool
    public let strategy: PoolStrategy
    public let autoCooldownThreshold: Int?
    public let nextAccountID: UUID?
    public let healthyCount: Int
    public let cooldownCount: Int
    public let disabledCount: Int
}
