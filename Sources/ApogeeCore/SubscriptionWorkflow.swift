import Foundation

struct SubscriptionWorkflow {
    let api: GeneratedAppStoreConnectAPI
    let app: AppStoreConnectApp
    let config: SubscriptionConfiguration
    let options: ReleaseExecutionOptions

    func run(createOnly: Bool) async throws -> ReleasePlan {
        try await api.perform(operation: "subscription configuration") {
            let identity = try await api.identity(appID: app.id, config: config)
            if createOnly {
                return try await create(identity)
            }
            guard let groupID = identity.groupID, let subscriptionID = identity.subscriptionID else {
                throw SubscriptionSyncFailure("Product missing. Run create-subscription, then preview sync-subscription again.")
            }
            return try await sync(identity: identity, groupID: groupID, subscriptionID: subscriptionID)
        }
    }

    private func initialPlan(_ identity: SubscriptionIdentity, createOnly: Bool) throws -> ReleasePlan {
        let title = createOnly ? "Create subscription identity only" : "Sync subscription settings"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = ReleasePlan.fingerprint(of: String(decoding: try encoder.encode(config), as: UTF8.self))
        return ReleasePlan(title: "\(title) for app \(app.id)", actions: [
            .init(kind: .unchanged, resource: "Configuration fingerprint", desiredValue: fingerprint),
            .init(kind: identity.groupID == nil ? .create : .unchanged,
                  resource: "Subscription group", field: identity.groupID ?? "new", desiredValue: config.groupReferenceName),
            .init(kind: identity.subscriptionID == nil ? .create : .unchanged,
                  resource: "Subscription", field: identity.subscriptionID ?? "new", currentValue: identity.state,
                  desiredValue: "\(config.productID) (\(config.name)) ONE_MONTH UPFRONT"),
        ]).targeting(app: app)
    }

    private func confirm(_ plan: ReleasePlan) throws {
        guard !plan.actions.contains(where: { $0.kind == .unsupported }) else {
            throw SubscriptionSyncFailure("Resolve all unsupported changes in the dry run before applying. No changes were made.")
        }
        if plan.hasDestructiveActions && !options.allowDestructive {
            throw ApogeeError.destructiveApplyRequiresConfirmation
        }
        if plan.hasChanges && plan.token != options.planToken {
            throw SubscriptionSyncFailure("Run a fresh dry run and supply its matching --plan-token.")
        }
        try Task.checkCancellation()
    }

    private func create(_ identity: SubscriptionIdentity) async throws -> ReleasePlan {
        var plan = try initialPlan(identity, createOnly: true)
        guard options.mode == .apply else { return plan }
        try confirm(plan)
        var groupID = identity.groupID
        if groupID == nil {
            let created = try await api.createSubscriptionGroup(appID: app.id, name: config.groupReferenceName)
            let observed = try await api.identity(appID: app.id, config: config)
            guard observed.groupID == created, observed.subscriptionID == nil else {
                throw SubscriptionStatusError.incompleteInventory
            }
            groupID = created
        }
        guard let groupID else { throw SubscriptionStatusError.incompleteInventory }
        var productID = identity.subscriptionID
        if productID == nil {
            try Task.checkCancellation()
            productID = try await api.createMonthlyProduct(groupID: groupID, config: config)
        }
        let observed = try await api.identity(appID: app.id, config: config)
        guard observed.groupID == groupID, observed.subscriptionID == productID else {
            throw SubscriptionSyncFailure("Created product could not be verified. Re-read before retrying.")
        }
        plan.actions.append(.init(kind: .verify, resource: "Subscription identity",
                                  desiredValue: "Group \(groupID), subscription \(productID ?? "unknown"). Run sync-subscription to configure it."))
        reportReviewState(observed, in: &plan)
        return plan
    }

    private func sync(identity: SubscriptionIdentity, groupID: String, subscriptionID: String) async throws -> ReleasePlan {
        var plan = try initialPlan(identity, createOnly: false)
        let locales = try await localizationChanges(groupID: groupID, subscriptionID: subscriptionID)
        plan.actions += locales.map(\.action)
        let current = try await api.planAvailability(subscriptionID: subscriptionID)
        let desired = config.availability.map {
            SubscriptionConfiguration.Availability(territories: $0.territories.sorted(),
                                                    availableInNewTerritories: $0.availableInNewTerritories)
        } ?? current?.settings
        if let desired {
            let removed = Set(current?.settings.territories ?? []).subtracting(desired.territories)
            let kind: PlannedActionKind = current == nil ? .create : (current?.settings == desired ? .unchanged : .update)
            plan.actions.append(.init(kind: kind, resource: "UPFRONT availability", field: current?.id ?? "new",
                                      currentValue: current?.settings.label, desiredValue: desired.label,
                                      isDestructive: !removed.isEmpty))
        }
        var prices = SubscriptionPricePlan()
        if let pricing = config.pricing {
            prices = try await .make(api: api, subscriptionID: subscriptionID, pricing: pricing,
                                     available: desired?.territories ?? [], today: String(Date().ISO8601Format().prefix(10)))
            plan.actions += prices.actions
        }
        guard options.mode == .apply else { return plan }
        try confirm(plan)
        for change in locales where change.action.kind != .unchanged {
            try Task.checkCancellation()
            try await change.write()
        }
        if let desired, current?.settings != desired {
            guard try await api.planAvailability(subscriptionID: subscriptionID) == current else {
                throw SubscriptionSyncFailure("Subscription availability changed. Run a fresh dry run.")
            }
            try await api.saveAvailability(subscriptionID: subscriptionID, id: current?.id, value: desired)
            guard try await api.planAvailability(subscriptionID: subscriptionID)?.settings == desired else {
                throw SubscriptionSyncFailure("Availability verification failed before pricing.")
            }
        }
        try await prices.apply(api: api, subscriptionID: subscriptionID)
        let observed = try await api.identity(appID: app.id, config: config)
        let verified = try await localizationChanges(groupID: groupID, subscriptionID: subscriptionID)
        guard observed.groupID == groupID, observed.subscriptionID == subscriptionID,
              try await api.planAvailability(subscriptionID: subscriptionID)?.settings == desired,
              verified.allSatisfy({ $0.action.kind == .unchanged }),
              verified.map(\.customAppName) == locales.map(\.customAppName) else {
            throw SubscriptionSyncFailure("Subscription read-back did not match. Inspect current state before retrying.")
        }
        try Task.checkCancellation()
        plan.actions.append(.init(kind: .verify, resource: "Subscription configuration",
                                  desiredValue: "Identity, requested localizations, availability and \(prices.expected.count) price territories matched."))
        reportReviewState(observed, in: &plan)
        return plan
    }

    private func reportReviewState(_ identity: SubscriptionIdentity, in plan: inout ReleasePlan) {
        let status = identity.state == "MISSING_METADATA" ? "Missing review metadata" : "Check review requirements separately"
        plan.actions.append(.init(kind: .unchanged, resource: "Subscription review", field: identity.state ?? "unknown",
                                  desiredValue: status + ". Purchases and restores have not been tested."))
    }

    private struct LocaleChange {
        let action: PlannedAction
        var customAppName: String?
        let write: () async throws -> Void
    }

    private func localizationChanges(groupID: String, subscriptionID: String) async throws -> [LocaleChange] {
        var changes: [LocaleChange] = []
        if let requested = config.groupLocalizations {
            let rows = try await api.groupLocalizations(groupID: groupID)
            for (locale, value) in requested.sorted(by: { $0.key < $1.key }) {
                let row = rows.first { $0.locale == locale }
                let same = row?.name == value.name && (value.customAppName == nil || row?.customAppName == value.customAppName)
                let action = PlannedAction(
                    kind: row == nil ? .create : (same ? .unchanged : .update),
                    resource: "Group localization", locale: locale, field: row?.id ?? "new",
                    currentValue: row.map { "\($0.name ?? "") / \($0.customAppName ?? "")" },
                    desiredValue: "\(value.name) / \(value.customAppName ?? row?.customAppName ?? "")"
                )
                changes.append(.init(action: action, customAppName: value.customAppName ?? row?.customAppName) {
                    try await api.saveGroupLocale(groupID: groupID, locale: locale, id: row?.id, value: value)
                })
            }
        }
        if let requested = config.localizations {
            let rows = try await api.subscriptionLocalizations(subscriptionID: subscriptionID)
            for (locale, value) in requested.sorted(by: { $0.key < $1.key }) {
                let row = rows.first { $0.locale == locale }
                let same = row?.name == value.name && row?.description == value.description
                let action = PlannedAction(
                    kind: row == nil ? .create : (same ? .unchanged : .update),
                    resource: "Subscription localization", locale: locale, field: row?.id ?? "new",
                    currentValue: row.map { "\($0.name ?? "") / \($0.description ?? "")" },
                    desiredValue: "\(value.name) / \(value.description)"
                )
                changes.append(.init(action: action) {
                    try await api.saveProductLocale(subscriptionID: subscriptionID, locale: locale, id: row?.id, value: value)
                })
            }
        }
        return changes
    }
}

private extension SubscriptionConfiguration.Availability {
    var label: String {
        "\(territories.count) territories, future=\(availableInNewTerritories) " + territories.joined(separator: ",")
    }
}
