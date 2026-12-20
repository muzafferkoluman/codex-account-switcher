import Foundation

/// Presentation data only. Credentials and authentication tokens never leave the core.
public struct AccountSnapshot: Encodable, Sendable {
    public struct Row: Encodable, Sendable {
        public let profile: AccountProfile
        public let title: String
        public let initials: String
        public let usage: WeeklyUsage?
        public let usageError: String?
        public let usageStatus: String
        public let subscriptionView: SubscriptionPresentation
        /// The saved login fell back to another workspace; choose the workspace again in Codex.
        public let workspaceReverted: Bool
        public let poolEntry: PoolEntrySnapshot
    }
    public let accounts: [Row]
    public let activeAccountID: UUID?
    public let activeAntigravityAccountID: UUID?
    public let activeRemainingPercent: Int?
    public let activeUsageWindow: StatusBarUsageWindow?
    public let settings: AppSettings
    public let pool: PoolSnapshot
    public let isMutating: Bool
    public let isAddingAccount: Bool
    public let addingProvider: AccountProvider?
    public let activeIdentityConfirmed: Bool
    public let antigravityActiveIdentityConfirmed: Bool
    public let error: String?
    public let strings: [String: String]?
}

extension AccountController {
    public func snapshot(includeStrings: Bool, now: Date = Date()) -> AccountSnapshot {
        var usages: [UUID: WeeklyUsage] = [:]
        usages.reserveCapacity(usageStates.count)
        for (id, state) in usageStates {
            if let displayed = state.displayedUsage {
                usages[id] = displayed
            }
        }
        let poolSnapshot = poolConfig.makeSnapshot(
            accounts: accounts,
            activeID: activeAccountID,
            usages: usages,
            window: settings.statusBarUsageWindow,
            revertedIDs: revertedWorkspaceAccountIDs,
            at: now
        )
        return AccountSnapshot(
            accounts: accounts.map { account in
                let usageState = usageStates[account.id]
                let subState = subscriptionStates[account.id] ?? .idle
                let historical = subscriptionSnapshots[account.id]
                return AccountSnapshot.Row(
                    profile: account,
                    title: account.preferredTitle,
                    initials: account.initials,
                    usage: usageState?.displayedUsage,
                    usageError: usageState?.presentationError,
                    usageStatus: usageState?.presentationStatus ?? "idle",
                    subscriptionView: SubscriptionPresentation(state: subState, historical: historical),
                    workspaceReverted: revertedWorkspaceAccountIDs.contains(account.id),
                    poolEntry: PoolEntrySnapshot(state: poolConfig.entry(for: account.id), at: now)
                )
            },
            activeAccountID: activeAccountID,
            activeAntigravityAccountID: activeAntigravityAccountID,
            activeRemainingPercent: activeRemainingPercent,
            activeUsageWindow: activeUsageWindow,
            settings: settings,
            pool: poolSnapshot,
            isMutating: isMutating,
            isAddingAccount: isAddingAccount,
            addingProvider: addingProvider,
            activeIdentityConfirmed: activeIdentityConfirmed,
            antigravityActiveIdentityConfirmed: antigravityActiveIdentityConfirmed,
            error: visibleError.map { $0.messageKey.map(text) ?? $0.message },
            strings: includeStrings ? L10n.allStrings(language: settings.language) : nil
        )
    }
}

private extension UsageViewState {
    var presentationStatus: String {
        switch self { case .idle: "idle"; case .loaded: "loaded"; case .stale: "stale"; case .unavailable: "unavailable" }
    }
    var presentationError: String? {
        switch self { case let .stale(_, error), let .unavailable(error): error; default: nil }
    }
}
