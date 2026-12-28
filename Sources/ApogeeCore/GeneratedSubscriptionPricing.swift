import AppStoreConnectGenerated
import Foundation

struct SubscriptionPoint: Equatable {
    let id: String
    let territory: String
    let currency: String
    let amount: String

    var label: String { "\(currency) \(amount) point=\(id)" }
}

extension GeneratedAppStoreConnectAPI {
    func desiredPoints(
        subscriptionID: String, pricing: SubscriptionConfiguration.Pricing, territories: [String]
    ) async throws -> [SubscriptionPoint] {
        let overrides = pricing.overrides ?? [:]
        guard Set(overrides.keys).isSubset(of: territories) else {
            throw SubscriptionSyncFailure("An override falls outside the selected pricing territories.")
        }
        let base = try await pricePoint(subscriptionID: subscriptionID, territory: pricing.baseTerritory,
                                        amount: pricing.basePrice)
        var points = [base.territory: base]
        let needed = Set(territories).subtracting(overrides.keys).subtracting([base.territory])
        if !needed.isEmpty {
            let equalized: [SubscriptionPoint] = try await allPages { client in
                let page = try await client.subscriptionPricePoints_equalizations_getToManyRelated(.init(
                    path: .init(id: base.id), query: .init(limit: 200, include: [.territory])
                ))
                let response = try page.ok.body.json
                return (try pricePoints(response), response.links.next, response.meta)
            }
            for point in equalized where needed.contains(point.territory) {
                guard points.updateValue(point, forKey: point.territory) == nil else {
                    throw SubscriptionSyncFailure("Apple returned ambiguous equivalent prices.")
                }
            }
        }
        for territory in overrides.keys.sorted() {
            if let amount = overrides[territory] {
                points[territory] = try await pricePoint(subscriptionID: subscriptionID, territory: territory, amount: amount)
            }
        }
        return try territories.map { territory in
            guard let point = points[territory] else {
                throw SubscriptionSyncFailure("No equivalent price for \(territory). Provide an explicit override.")
            }
            return point
        }
    }

    private func pricePoint(subscriptionID: String, territory: String, amount: String) async throws -> SubscriptionPoint {
        let rows: [SubscriptionPoint] = try await allPages { client in
            let page = try await client.subscriptions_pricePoints_getToManyRelated(.init(
                path: .init(id: subscriptionID),
                query: .init(filter_lbrack_territory_rbrack_: [territory], limit: 200, include: [.territory])
            ))
            let response = try page.ok.body.json
            return (try pricePoints(response), response.links.next, response.meta)
        }
        let matches = rows.filter { priceAmount($0.amount) == priceAmount(amount) }
        guard rows.allSatisfy({ $0.territory == territory }), matches.count == 1, let point = matches.first else {
            throw SubscriptionSyncFailure("Expected one Apple price point for \(territory) at \(amount). Check the local amount.")
        }
        return point
    }

    private func pricePoints(_ response: Components.Schemas.SubscriptionPricePointsResponse) throws -> [SubscriptionPoint] {
        var currencies: [String: String] = [:]
        for territory in response.included ?? [] {
            guard let currency = territory.attributes?.currency, currency.wholeMatch(of: #/[A-Z]{3}/#) != nil,
                  currencies.updateValue(currency, forKey: territory.id) == nil else {
                throw SubscriptionStatusError.incompleteInventory
            }
        }
        return try response.data.map { point in
            guard !point.id.isEmpty, let code = point.relationships?.territory?.data?.id,
                  let currency = currencies[code], let amount = point.attributes?.customerPrice,
                  priceAmount(amount) != nil else {
                throw SubscriptionStatusError.incompleteInventory
            }
            return .init(id: point.id, territory: code, currency: currency, amount: amount)
        }
    }

    // This POST computes Apple's subscriber impact without saving a price.
    func pricePreview(subscriptionID: String, points: [SubscriptionPoint], date: String) async throws -> [String: String] {
        guard !points.isEmpty else { return [:] }
        let request = Components.Schemas.SubscriptionPriceChangePreviewCreateRequest(data: .init(
            attributes: .init(proposedChanges: points.map {
                .init(basePricePointId: $0.id, startDate: date, territoryId: $0.territory)
            }),
            relationships: .init(subscription: .init(data: .init(id: subscriptionID, _type: .subscriptions))),
            _type: .subscriptionPriceChangePreviews
        ))
        let output = try await client().subscriptionPriceChangePreviews_createInstance(.init(body: .json(request)))
        let rows = try output.created.body.json.data.attributes?.changeResults ?? []
        var results: [String: String] = [:]
        for row in rows {
            guard let territory = row.territoryId, let change = row.changeType,
                  results.updateValue(change.rawValue, forKey: territory) == nil else {
                throw SubscriptionStatusError.incompleteInventory
            }
        }
        guard Set(results.keys) == Set(points.map(\.territory)) else {
            throw SubscriptionSyncFailure("The Apple price preview did not cover exactly the requested territories.")
        }
        return results
    }

    func createPrice(subscriptionID: String, point: SubscriptionPoint, date: String?, preserve: Bool?) async throws {
        let request = Components.Schemas.SubscriptionPriceCreateRequest(data: .init(
            attributes: .init(planType: .UPFRONT, preserveCurrentPrice: preserve, startDate: date),
            relationships: .init(
                subscription: .init(data: .init(id: subscriptionID, _type: .subscriptions)),
                subscriptionPricePoint: .init(data: .init(id: point.id, _type: .subscriptionPricePoints)),
                territory: .init(data: .init(id: point.territory, _type: .territories))
            ), _type: .subscriptionPrices
        ))
        let output = try await client().subscriptionPrices_createInstance(.init(body: .json(request)))
        _ = try output.created.body.json
    }
}
