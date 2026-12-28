import Foundation

struct SubscriptionPricePlan {
    typealias Price = SubscriptionStatus.Price

    struct Change {
        let point: SubscriptionPoint
        let before: [Price]
        let date: String?
        let preserve: Bool?

        func verify(_ rows: [Price]) throws {
            let added = rows.filter { !before.contains($0) }
            guard rows.count == before.count + 1, before.allSatisfy(rows.contains),
                  added.count == 1, let price = added.first, price.matches(point),
                  price.startDate == date, preserve == nil || price.preserved == preserve else {
                throw SubscriptionSyncFailure("Price verification failed in \(point.territory). Inspect the schedule and run a new dry run.")
            }
        }
    }

    var actions: [PlannedAction] = []
    var changes: [Change] = []
    var expected: [String: [Price]] = [:]

    static func make(
        api: GeneratedAppStoreConnectAPI, subscriptionID: String,
        pricing: SubscriptionConfiguration.Pricing, available: [String], today: String
    ) async throws -> Self {
        let selected = (pricing.territories ?? available).sorted()
        guard !selected.isEmpty, Set(selected).isSubset(of: available) else {
            throw SubscriptionSyncFailure("Select at least one pricing territory within subscription availability.")
        }
        let points = try await api.desiredPoints(subscriptionID: subscriptionID, pricing: pricing, territories: selected)
        let rows = try await api.subscriptionPrices(subscriptionID: subscriptionID, checkTiers: true)
        let inventory = Dictionary(grouping: rows, by: \.territory)
        let omitted = Set(available).subtracting(selected).sorted()
        var result = Self()
        result.actions.append(.init(kind: .unchanged, resource: "Price coverage",
                                    field: "\(selected.count) selected of \(available.count), omitted \(omitted.count)",
                                    desiredValue: omitted.joined(separator: ", ")))
        var pending: [SubscriptionPoint] = []
        for point in points {
            let history = inventory[point.territory] ?? []
            result.expected[point.territory] = history
            if result.needsPreview(point, history: history, date: pricing.effectiveDate, today: today) {
                pending.append(point)
            }
        }
        if let date = pricing.effectiveDate, !pending.isEmpty {
            let preview = try await api.pricePreview(subscriptionID: subscriptionID, points: pending, date: date)
            for point in pending {
                let history = inventory[point.territory] ?? []
                guard let current = history.last, let old = priceAmount(current.customerPrice),
                      let new = priceAmount(point.amount) else { throw SubscriptionStatusError.incompleteInventory }
                switch preview[point.territory] {
                case "INCREASE_PRESERVABLE" where new > old:
                    result.add(point, history: history, date: date, preserve: true, reason: "Increase, keep existing price")
                case "DECREASE_NOT_PRESERVABLE" where new < old:
                    if pricing.allowDecreases == true {
                        result.add(point, history: history, date: date, preserve: false, reason: "Decrease for all subscribers")
                    } else {
                        result.block(point, history, "Decrease affects existing subscribers. Set allowDecreases to true to confirm.")
                    }
                default:
                    result.block(point, history, "Apple did not confirm a supported price change.")
                }
            }
        }
        return result
    }

    private mutating func needsPreview(
        _ point: SubscriptionPoint, history: [Price], date: String?, today: String
    ) -> Bool {
        guard history.allSatisfy({ price in
            price.currency == point.currency && price.planType == "UPFRONT" &&
                (price.startDate.map(validSubscriptionDate) ?? true) && priceAmount(price.customerPrice) != nil
        }), Set(history.map(\.startDate)).count == history.count else {
            block(point, history, "Unknown or ambiguous payment plan, currency or dates.")
            return false
        }
        let active = history.last { ($0.startDate ?? "") <= today }
        let future = history.filter { ($0.startDate ?? "") > today }
        if let scheduled = future.first {
            if future.count == 1, let active, let old = priceAmount(active.customerPrice),
               let new = priceAmount(point.amount), scheduled.matches(point), scheduled.startDate == date,
               old != new, scheduled.preserved == (new > old) {
                unchanged(point, history, "Already scheduled")
            } else {
                block(point, history, "Conflicting scheduled price. Resolve it separately or exclude this territory.")
            }
            return false
        }
        guard let active else {
            if date == nil {
                add(point, history: history, date: nil, preserve: nil, reason: "Initial price")
            } else {
                block(point, history, "No current price. Set the initial price separately without an effective date.")
            }
            return false
        }
        if active.matches(point) {
            unchanged(point, history, "Current price matches")
            return false
        }
        guard active.startDate != today else {
            block(point, history, "A price starts today. Wait for the storefront transition before scheduling another change.")
            return false
        }
        guard let date, date > today else {
            block(point, history, "Changing an existing price requires a future effectiveDate and preserveCurrentPrice=true.")
            return false
        }
        return true
    }

    private mutating func block(_ point: SubscriptionPoint, _ history: [Price], _ reason: String) {
        actions.append(.init(kind: .unsupported, resource: "Subscription price", locale: point.territory,
                             field: reason, currentValue: history.summary, desiredValue: point.label))
    }

    private mutating func unchanged(_ point: SubscriptionPoint, _ history: [Price], _ reason: String) {
        actions.append(.init(kind: .unchanged, resource: "Subscription price", locale: point.territory,
                             field: reason, currentValue: history.summary, desiredValue: point.label))
    }

    private mutating func add(
        _ point: SubscriptionPoint, history: [Price], date: String?, preserve: Bool?, reason: String
    ) {
        let terms = "start=\(date ?? "initial") preserve=\(preserve.map(String.init) ?? "n/a")"
        actions.append(.init(kind: .create, resource: "Subscription price", locale: point.territory,
                             field: reason, currentValue: history.summary, desiredValue: "\(point.label) \(terms)",
                             isDestructive: preserve == false))
        changes.append(.init(point: point, before: history, date: date, preserve: preserve))
    }

    mutating func apply(api: GeneratedAppStoreConnectAPI, subscriptionID: String) async throws {
        for change in changes {
            try Task.checkCancellation()
            let code = change.point.territory
            let current = try await api.subscriptionPrices(subscriptionID: subscriptionID, territory: code, checkTiers: true)
            guard current == change.before, change.date.map({ $0 > Date().ISO8601Format().prefix(10) }) ?? true else {
                throw SubscriptionSyncFailure("Price schedule changed or date passed in \(code). Run a new dry run.")
            }
            try await api.createPrice(subscriptionID: subscriptionID, point: change.point,
                                      date: change.date, preserve: change.preserve)
            let result = try await api.subscriptionPrices(subscriptionID: subscriptionID, territory: code, checkTiers: true)
            try change.verify(result)
            expected[code] = result
        }
        guard !expected.isEmpty else { return }
        let final = try await api.subscriptionPrices(subscriptionID: subscriptionID, checkTiers: true)
        let byTerritory = Dictionary(grouping: final, by: \.territory)
        for (code, rows) in expected where byTerritory[code] != rows {
            throw SubscriptionSyncFailure("Final subscription price comparison failed in \(code). Review before retrying.")
        }
    }
}

private extension SubscriptionStatus.Price {
    func matches(_ point: SubscriptionPoint) -> Bool {
        territory == point.territory && planType == "UPFRONT" && pricePointID == point.id &&
            currency == point.currency && priceAmount(customerPrice) == priceAmount(point.amount)
    }
}

private extension Array where Element == SubscriptionStatus.Price {
    var summary: String? {
        guard !isEmpty else { return nil }
        return map { price in
            let preserved = price.preserved.map(String.init) ?? "unknown"
            return "\(price.currency) \(price.customerPrice) point=\(price.pricePointID) " +
                "plan=\(price.planType ?? "unknown") start=\(price.startDate ?? "initial") preserved=\(preserved) id=\(price.id)"
        }.joined(separator: "\n")
    }
}
