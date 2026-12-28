import AppStoreConnectGenerated
import Foundation

struct SubscriptionIdentity: Equatable {
    let groupID: String?
    let subscriptionID: String?
    let state: String?
}

struct SubscriptionAvailabilityRecord: Equatable {
    let id: String
    let settings: SubscriptionConfiguration.Availability
}

extension GeneratedAppStoreConnectAPI {
    func identity(appID: String, config: SubscriptionConfiguration) async throws -> SubscriptionIdentity {
        let groups = try await subscriptionGroups(appID: appID)
        let matching = groups.filter { $0.attributes?.referenceName == config.groupReferenceName }
        guard matching.count <= 1, groups.allSatisfy({ $0.attributes?.referenceName?.isEmpty == false }) else {
            throw SubscriptionSyncFailure("Subscription group names are ambiguous or missing.")
        }
        guard let (group, product) = try await subscription(in: groups, productID: config.productID) else {
            return .init(groupID: matching.first?.id, subscriptionID: nil, state: nil)
        }
        guard group.id == matching.first?.id, product.attributes?.name == config.name,
              product.attributes?.subscriptionPeriod == .ONE_MONTH else {
            throw SubscriptionSyncFailure("Product identity, group, name or period differs. Check the configuration.")
        }
        guard product.attributes?.multiSeatStatus == .DISABLED else {
            throw SubscriptionSyncFailure("Cannot verify that multiseat billing is disabled. Check the product in App Store Connect.")
        }
        return .init(groupID: group.id, subscriptionID: product.id, state: product.attributes?.state?.rawValue)
    }

    func createSubscriptionGroup(appID: String, name: String) async throws -> String {
        let request = Components.Schemas.SubscriptionGroupCreateRequest(data: .init(
            attributes: .init(referenceName: name),
            relationships: .init(app: .init(data: .init(id: appID, _type: .apps))),
            _type: .subscriptionGroups
        ))
        let output = try await client().subscriptionGroups_createInstance(.init(body: .json(request)))
        return try output.created.body.json.data.id
    }

    func createMonthlyProduct(groupID: String, config: SubscriptionConfiguration) async throws -> String {
        let request = Components.Schemas.SubscriptionCreateRequest(data: .init(
            attributes: .init(name: config.name, productId: config.productID, subscriptionPeriod: .ONE_MONTH),
            relationships: .init(group: .init(data: .init(id: groupID, _type: .subscriptionGroups))),
            _type: .subscriptions
        ))
        let output = try await client().subscriptions_createInstance(.init(body: .json(request)))
        return try output.created.body.json.data.id
    }

    func saveGroupLocale(groupID: String, locale: String, id: String?,
                         value: SubscriptionConfiguration.GroupLocale) async throws {
        if let id {
            let request = Components.Schemas.SubscriptionGroupLocalizationUpdateRequest(data: .init(
                attributes: .init(customAppName: value.customAppName, name: value.name),
                id: id, _type: .subscriptionGroupLocalizations
            ))
            let output = try await client().subscriptionGroupLocalizations_updateInstance(.init(
                path: .init(id: id), body: .json(request)
            ))
            guard try output.ok.body.json.data.id == id else { throw SubscriptionStatusError.incompleteInventory }
        } else {
            let request = Components.Schemas.SubscriptionGroupLocalizationCreateRequest(data: .init(
                attributes: .init(customAppName: value.customAppName, locale: locale, name: value.name),
                relationships: .init(subscriptionGroup: .init(data: .init(id: groupID, _type: .subscriptionGroups))),
                _type: .subscriptionGroupLocalizations
            ))
            let output = try await client().subscriptionGroupLocalizations_createInstance(.init(body: .json(request)))
            _ = try output.created.body.json
        }
    }

    func saveProductLocale(subscriptionID: String, locale: String, id: String?,
                           value: SubscriptionConfiguration.ProductLocale) async throws {
        if let id {
            let request = Components.Schemas.SubscriptionLocalizationUpdateRequest(data: .init(
                attributes: .init(description: value.description, name: value.name),
                id: id, _type: .subscriptionLocalizations
            ))
            let output = try await client().subscriptionLocalizations_updateInstance(.init(
                path: .init(id: id), body: .json(request)
            ))
            guard try output.ok.body.json.data.id == id else { throw SubscriptionStatusError.incompleteInventory }
        } else {
            let request = Components.Schemas.SubscriptionLocalizationCreateRequest(data: .init(
                attributes: .init(description: value.description, locale: locale, name: value.name),
                relationships: .init(subscription: .init(data: .init(id: subscriptionID, _type: .subscriptions))),
                _type: .subscriptionLocalizations
            ))
            let output = try await client().subscriptionLocalizations_createInstance(.init(body: .json(request)))
            _ = try output.created.body.json
        }
    }

    func planAvailability(subscriptionID: String) async throws -> SubscriptionAvailabilityRecord? {
        let plans: [Components.Schemas.SubscriptionPlanAvailability] = try await allPages { client in
            let page = try await client.subscriptions_planAvailabilities_getToManyRelated(.init(
                path: .init(id: subscriptionID), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data, response.links.next, response.meta)
        }
        guard let plan = plans.first else { return nil }
        guard plans.count == 1, !plan.id.isEmpty, plan.attributes?.planType == .UPFRONT,
              let future = plan.attributes?.availableInNewTerritories else {
            throw SubscriptionSyncFailure("Expected one UPFRONT availability plan with a known future-territory setting.")
        }
        let codes: [String] = try await allPages { client in
            let page = try await client.subscriptionPlanAvailabilities_availableTerritories_getToManyRelated(.init(
                path: .init(id: plan.id), query: .init(limit: 200)
            ))
            let response = try page.ok.body.json
            return (response.data.map(\.id), response.links.next, response.meta)
        }
        guard codes.allSatisfy({ $0.wholeMatch(of: #/[A-Z]{3}/#) != nil }), Set(codes).count == codes.count else {
            throw SubscriptionStatusError.incompleteInventory
        }
        return .init(id: plan.id, settings: .init(territories: codes.sorted(), availableInNewTerritories: future))
    }

    func saveAvailability(subscriptionID: String, id: String?, value: SubscriptionConfiguration.Availability) async throws {
        if let id {
            let request = Components.Schemas.SubscriptionPlanAvailabilityUpdateRequest(data: .init(
                attributes: .init(availableInNewTerritories: value.availableInNewTerritories), id: id,
                relationships: .init(availableTerritories: .init(data: value.territories.map {
                    .init(id: $0, _type: .territories)
                })), _type: .subscriptionPlanAvailabilities
            ))
            let output = try await client().subscriptionPlanAvailabilities_updateInstance(.init(
                path: .init(id: id), body: .json(request)
            ))
            guard try output.ok.body.json.data.id == id else { throw SubscriptionStatusError.incompleteInventory }
        } else {
            let request = Components.Schemas.SubscriptionPlanAvailabilityCreateRequest(data: .init(
                attributes: .init(availableInNewTerritories: value.availableInNewTerritories, planType: .UPFRONT),
                relationships: .init(
                    availableTerritories: .init(data: value.territories.map { .init(id: $0, _type: .territories) }),
                    subscription: .init(data: .init(id: subscriptionID, _type: .subscriptions))
                ), _type: .subscriptionPlanAvailabilities
            ))
            let output = try await client().subscriptionPlanAvailabilities_createInstance(.init(body: .json(request)))
            _ = try output.created.body.json
        }
    }
}
