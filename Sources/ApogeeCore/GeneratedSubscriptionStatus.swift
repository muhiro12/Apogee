import AppStoreConnectGenerated
import Foundation

extension GeneratedAppStoreConnectAPI: SubscriptionStatusAPI {
    func subscriptionStatus(app: AppStoreConnectApp, productID: String) async throws -> SubscriptionStatus {
        try await perform(operation: "subscription status") {
            let (group, product) = try await subscription(appID: app.id, productID: productID)
            let groupLocales = try await groupLocalizations(groupID: group.id)
            let locales = try await subscriptionLocalizations(subscriptionID: product.id)
            let (future, territories) = try await subscriptionAvailability(product)
            let prices = try await subscriptionPrices(subscriptionID: product.id)
            return SubscriptionStatus(
                app: app, groupID: group.id, groupReferenceName: group.attributes?.referenceName,
                groupLocalizations: groupLocales, subscriptionID: product.id, productID: productID,
                name: product.attributes?.name, state: product.attributes?.state?.rawValue,
                subscriptionPeriod: product.attributes?.subscriptionPeriod?.rawValue, localizations: locales,
                availableInNewTerritories: future, availableTerritories: territories, prices: prices
            )
        }
    }

    private func subscription(
        appID: String, productID: String
    ) async throws -> (Components.Schemas.SubscriptionGroup, Components.Schemas.Subscription) {
        let groups: [Components.Schemas.SubscriptionGroup] = try await allPages { client in
            let page = try await client.apps_subscriptionGroups_getToManyRelated(.init(
                path: .init(id: appID), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data, response.links.next, response.meta)
        }
        try validateIdentifiers(groups.map(\.id))
        var match: (Components.Schemas.SubscriptionGroup, Components.Schemas.Subscription)?
        for group in groups {
            let products: [Components.Schemas.Subscription] = try await allPages { client in
                let page = try await client.subscriptionGroups_subscriptions_getToManyRelated(.init(
                    path: .init(id: group.id),
                    query: .init(filter_lbrack_productId_rbrack_: [productID], limit: 200)
                ))
                let response = try page.ok.body.json
                return (response.data, response.links.next, response.meta)
            }
            for product in products {
                try checkLink(product.relationships?.group?.data?.id, expected: group.id)
                guard !product.id.isEmpty, product.attributes?.productId == productID else {
                    throw SubscriptionStatusError.incompleteInventory
                }
                guard match == nil else { throw SubscriptionStatusError.ambiguous }
                match = (group, product)
            }
        }
        guard let match else { throw SubscriptionStatusError.notFound }
        return match
    }

    private func groupLocalizations(groupID: String) async throws -> [SubscriptionStatus.Localization] {
        let rows: [Components.Schemas.SubscriptionGroupLocalization] = try await allPages { client in
            let page = try await client.subscriptionGroups_subscriptionGroupLocalizations_getToManyRelated(.init(
                path: .init(id: groupID), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data, response.links.next, response.meta)
        }
        return try checkedLocalizations(rows.map { row in
            try checkLink(row.relationships?.subscriptionGroup?.data?.id, expected: groupID)
            let attributes = row.attributes
            return .init(id: row.id, locale: attributes?.locale ?? "", name: attributes?.name,
                         customAppName: attributes?.customAppName, description: nil, state: attributes?.state?.rawValue)
        })
    }

    private func subscriptionLocalizations(subscriptionID: String) async throws -> [SubscriptionStatus.Localization] {
        let rows: [Components.Schemas.SubscriptionLocalization] = try await allPages { client in
            let page = try await client.subscriptions_subscriptionLocalizations_getToManyRelated(.init(
                path: .init(id: subscriptionID), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data, response.links.next, response.meta)
        }
        return try checkedLocalizations(rows.map { row in
            try checkLink(row.relationships?.subscription?.data?.id, expected: subscriptionID)
            let attributes = row.attributes
            return .init(id: row.id, locale: attributes?.locale ?? "", name: attributes?.name,
                         customAppName: nil, description: attributes?.description, state: attributes?.state?.rawValue)
        })
    }

    private func checkedLocalizations(
        _ rows: [SubscriptionStatus.Localization]
    ) throws -> [SubscriptionStatus.Localization] {
        try validateIdentifiers(rows.map(\.id))
        try validateIdentifiers(rows.map(\.locale))
        return rows.sorted { $0.locale < $1.locale }
    }

    private func subscriptionAvailability(_ product: Components.Schemas.Subscription) async throws -> (Bool?, [String]) {
        let result = try await client().subscriptions_subscriptionAvailability_getToOneRelated(.init(
            path: .init(id: product.id), query: .init()
        ))
        let availability = try result.ok.body.json.data
        try checkLink(product.relationships?.subscriptionAvailability?.data?.id, expected: availability.id)
        guard !availability.id.isEmpty else { throw SubscriptionStatusError.incompleteInventory }
        let territories: [String] = try await allPages { client in
            let page = try await client.subscriptionAvailabilities_availableTerritories_getToManyRelated(.init(
                path: .init(id: availability.id), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data.map(\.id), response.links.next, response.meta)
        }
        try validateIdentifiers(territories)
        guard territories.allSatisfy({ $0.wholeMatch(of: #/[A-Z]{3}/#) != nil }) else {
            throw SubscriptionStatusError.incompleteInventory
        }
        return (availability.attributes?.availableInNewTerritories, territories.sorted())
    }

    private func subscriptionPrices(subscriptionID: String) async throws -> [SubscriptionStatus.Price] {
        let prices: [SubscriptionStatus.Price] = try await allPages { client in
            let page = try await client.subscriptions_prices_getToManyRelated(.init(
                path: .init(id: subscriptionID), query: .init(limit: 200, include: [.territory, .subscriptionPricePoint])
            ))
            let response = try page.ok.body.json
            return (try priceRecords(response), response.links.next, response.meta)
        }
        try validateIdentifiers(prices.map(\.id))
        return prices.sorted {
            ($0.territory, $0.startDate ?? "", $0.id) < ($1.territory, $1.startDate ?? "", $1.id)
        }
    }

    private func priceRecords(_ page: Components.Schemas.SubscriptionPricesResponse) throws -> [SubscriptionStatus.Price] {
        var currencies: [String: String] = [:]
        var points: [String: (amount: String, territory: String?)] = [:]
        for included in page.included ?? [] {
            switch included {
            case .territories(let territory):
                guard territory.id.wholeMatch(of: #/[A-Z]{3}/#) != nil,
                      let currency = territory.attributes?.currency, currency.wholeMatch(of: #/[A-Z]{3}/#) != nil,
                      currencies.updateValue(currency, forKey: territory.id) == nil else {
                    throw SubscriptionStatusError.incompleteInventory
                }
            case .subscriptionPricePoints(let point):
                guard !point.id.isEmpty, let amount = point.attributes?.customerPrice,
                      amount.wholeMatch(of: #/[0-9]+(\.[0-9]+)?/#) != nil,
                      points[point.id] == nil else {
                    throw SubscriptionStatusError.incompleteInventory
                }
                points[point.id] = (amount, point.relationships?.territory?.data?.id)
            }
        }
        return try page.data.map { row in
            guard let territory = row.relationships?.territory?.data?.id, let currency = currencies[territory],
                  let pointID = row.relationships?.subscriptionPricePoint?.data?.id, let point = points[pointID] else {
                throw SubscriptionStatusError.incompleteInventory
            }
            try checkLink(point.territory, expected: territory)
            return .init(id: row.id, territory: territory, pricePointID: pointID, currency: currency,
                         customerPrice: point.amount, planType: row.attributes?.planType?.rawValue,
                         startDate: row.attributes?.startDate, preserved: row.attributes?.preserved)
        }
    }

    private func checkLink(_ id: String?, expected: String) throws {
        if let id, id != expected { throw SubscriptionStatusError.incompleteInventory }
    }

    private func validateIdentifiers(_ ids: [String]) throws {
        guard !ids.contains(""), Set(ids).count == ids.count else {
            throw SubscriptionStatusError.incompleteInventory
        }
    }
}
