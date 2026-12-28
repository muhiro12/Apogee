import ApogeeCore
@testable import apogee
import Foundation
import HTTPTypes
import MCP
import OpenAPIRuntime
import Testing

private typealias Object = [String: Any]
private let changeDate = "2099-05-01"

private func configuration(
    pricing: Object? = nil, availability: [String]? = nil, locales: Bool = false,
    extra: Object = [:]
) throws -> Data {
    var object: Object = [
        "appID": "app", "productID": "example.month", "name": "Monthly", "groupReferenceName": "Access",
        "subscriptionPeriod": "ONE_MONTH", "planType": "UPFRONT",
    ]
    object["pricing"] = pricing
    if let availability {
        object["availability"] = ["territories": availability, "availableInNewTerritories": true] as Object
    }
    if locales {
        object["groupLocalizations"] = ["en-US": ["name": "Access", "customAppName": "Example"]]
        object["localizations"] = ["en-US": ["name": "Monthly", "description": "One month"]]
    }
    object.merge(extra) { _, new in new }
    return try JSONSerialization.data(withJSONObject: object)
}

private func scheduled(_ extra: Object = [:]) throws -> Data {
    try configuration(pricing: [
        "baseTerritory": "USA", "basePrice": "4.99", "effectiveDate": changeDate, "preserveCurrentPrice": true,
    ].merging(extra) { _, new in new })
}

private actor SubscriptionStore: ClientTransport {
    let scenario: String
    private(set) var writes: [String] = []
    private(set) var previews = 0
    private(set) var posted: [String] = []
    private var group: Bool
    private var product: Bool
    private var available: [String]?
    private var future = false
    private var groupLocale: Object?
    private var locale: Object?
    private var prices: [String: [Object]] = [:]

    init(_ scenario: String = "existing") {
        self.scenario = scenario
        group = scenario != "new"
        product = group
        if scenario == "new" { return }
        available = ["CAN", "USA"]
        for code in available ?? [] {
            let amount = scenario == "decrease" ? "9.99" : "2.99"
            prices[code] = [Self.price(code, point: "old-" + code, amount: amount)]
        }
        if scenario == "conflict" {
            prices["CAN"]?.append(Self.price("CAN", point: "other", amount: "6.99", date: changeDate, preserve: true))
        }
        if scenario == "update" || scenario == "lost-custom-name" {
            groupLocale = ["name": "Old", "locale": "en-US", "customAppName": "Original"]
            locale = ["name": "Old", "locale": "en-US", "description": "Old"]
        }
    }

    private static func price(
        _ code: String, point: String, amount: String, date: String? = nil, preserve: Bool? = nil
    ) -> Object {
        var attributes: Object = ["planType": "UPFRONT"]
        attributes["startDate"] = date
        attributes["preserved"] = preserve
        return [
            "type": "subscriptionPrices", "id": "price-" + point, "attributes": attributes, "amount": amount,
            "relationships": [
                "territory": ["data": ["type": "territories", "id": code]],
                "subscriptionPricePoint": ["data": ["type": "subscriptionPricePoints", "id": point]],
            ],
        ]
    }

    private func territory(_ code: String) -> Object {
        ["type": "territories", "id": code, "attributes": ["currency": ["USA": "USD", "CAN": "CAD", "JPN": "JPY"][code]!]]
    }

    private func point(_ code: String, id: String, amount: String) -> Object {
        ["type": "subscriptionPricePoints", "id": id, "attributes": ["customerPrice": amount],
         "relationships": ["territory": ["data": ["type": "territories", "id": code]]]]
    }

    private func schedule(_ codes: [String]) throws -> (HTTPTypes.HTTPResponse, HTTPBody?) {
        var included: [Object] = []
        var data: [Object] = []
        for code in codes {
            included.append(territory(code))
            for var price in prices[code] ?? [] {
                if scenario == "tiers" {
                    var links = price["relationships"] as! Object
                    links["additionalPriceTiers"] = ["data": [["type": "subscriptionPriceTiers", "id": "tier"]]]
                    price["relationships"] = links
                }
                let id = String((price["id"] as! String).dropFirst(6))
                let amount = price.removeValue(forKey: "amount") as! String
                included.append(point(code, id: id, amount: amount))
                data.append(price)
            }
        }
        return try jsonResponse(["data": data, "included": included, "links": ["self": "unused"]])
    }

    func send(
        _ request: HTTPTypes.HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPTypes.HTTPResponse, HTTPBody?) {
        let path = request.path ?? ""
        let route = path.components(separatedBy: "?")[0]
        var payload: Object = [:]
        if let body {
            let bytes = try await Data(collecting: body, upTo: 100_000)
            let document = try JSONSerialization.jsonObject(with: bytes) as! Object
            payload = document["data"] as! Object
        }
        let attributes = payload["attributes"] as? Object ?? [:]
        let relationships = payload["relationships"] as? [String: Object] ?? [:]
        let ids = relationships.compactMapValues { ($0["data"] as? Object)?["id"] as? String }
        let links = ["self": "unused"]
        if request.method != .get && route != "/v1/subscriptionPriceChangePreviews" {
            writes.append(route)
        }
        let status = request.method == .post ? 201 : 200
        func response(_ data: Any) throws -> (HTTPTypes.HTTPResponse, HTTPBody?) {
            try jsonResponse(["data": data, "links": links], status: status)
        }
        let groupRow: Object = ["type": "subscriptionGroups", "id": "group", "attributes": ["referenceName": "Access"]]
        var productAttributes = [
            "name": "Monthly", "productId": "example.month", "subscriptionPeriod": "ONE_MONTH", "state": "MISSING_METADATA",
        ]
        if scenario != "unknown-seats" {
            productAttributes["multiSeatStatus"] = scenario == "multiseat" ? "ENABLED" : "DISABLED"
        }
        let productRow: Object = ["type": "subscriptions", "id": "sub", "attributes": productAttributes]
        switch route {
        case "/v1/apps/app":
            return try response(["type": "apps", "id": "app"])
        case "/v1/apps/app/subscriptionGroups":
            return try response(group ? [groupRow] : [])
        case "/v1/subscriptionGroups/group/subscriptions":
            #expect(path.contains("multiSeatStatus"))
            return try response(product ? [productRow] : [])
        case "/v1/subscriptionGroups":
            #expect(ids["app"] == "app" && attributes["referenceName"] as? String == "Access")
            group = true
            return try response(groupRow)
        case "/v1/subscriptions":
            #expect(ids["group"] == "group" && attributes["productId"] as? String == "example.month")
            #expect(attributes["subscriptionPeriod"] as? String == "ONE_MONTH")
            product = true
            return try response(productRow)
        case "/v1/subscriptionGroups/group/subscriptionGroupLocalizations":
            return try response(groupLocale.map { [["type": "subscriptionGroupLocalizations", "id": "gl", "attributes": $0] as Object] } ?? [])
        case "/v1/subscriptions/sub/subscriptionLocalizations":
            return try response(locale.map { [["type": "subscriptionLocalizations", "id": "pl", "attributes": $0] as Object] } ?? [])
        case "/v1/subscriptionGroupLocalizations", "/v1/subscriptionGroupLocalizations/gl":
            #expect(request.method == .patch || ids["subscriptionGroup"] == "group")
            groupLocale = (groupLocale ?? [:]).merging(attributes) { _, new in new }
            if scenario == "lost-custom-name" { groupLocale?["customAppName"] = nil }
            return try response(["type": "subscriptionGroupLocalizations", "id": "gl"])
        case "/v1/subscriptionLocalizations", "/v1/subscriptionLocalizations/pl":
            #expect(request.method == .patch || ids["subscription"] == "sub")
            locale = (locale ?? [:]).merging(attributes) { _, new in new }
            return try response(["type": "subscriptionLocalizations", "id": "pl"])
        case "/v1/subscriptions/sub/planAvailabilities":
            let row: Object = ["id": "plan", "type": "subscriptionPlanAvailabilities",
                               "attributes": ["planType": "UPFRONT", "availableInNewTerritories": future] as Object]
            return try response(available == nil ? [] : [row])
        case "/v1/subscriptionPlanAvailabilities/plan/availableTerritories":
            return try response((available ?? []).map(territory))
        case "/v1/subscriptionPlanAvailabilities", "/v1/subscriptionPlanAvailabilities/plan":
            if request.method == .post {
                #expect(ids["subscription"] == "sub" && attributes["planType"] as? String == "UPFRONT")
            }
            available = (relationships["availableTerritories"]?["data"] as? [[String: String]])?.compactMap { $0["id"] }
            future = attributes["availableInNewTerritories"] as? Bool ?? false
            return try response(["type": "subscriptionPlanAvailabilities", "id": "plan"])
        case "/v1/subscriptions/sub/pricePoints", "/v1/subscriptionPricePoints/base/equalizations":
            let second = path.contains("cursor=second")
            let equalized = route.hasSuffix("equalizations")
            let japan = path.contains("JPN")
            let code = equalized ? "CAN" : (japan ? "JPN" : "USA")
            let id = equalized ? "cad" : (japan ? "override" : "base")
            let amount = equalized ? "5.99" : (japan ? "480" : "4.990")
            var pageLinks = links
            if equalized && !second {
                pageLinks["next"] = "https://api.appstoreconnect.apple.com" + path + "&cursor=second"
            }
            let rows = equalized && (!second || scenario == "missing") ? [] : [point(code, id: id, amount: amount)]
            return try jsonResponse(["data": rows, "included": [territory(code)], "links": pageLinks])
        case "/v1/subscriptions/sub/prices":
            #expect(path.contains("additionalPriceTiers"))
            let query = URLComponents(string: path)?.queryItems
            if let code = query?.first(where: { $0.name == "filter[territory]" })?.value {
                if scenario == "race", posted.isEmpty {
                    prices[code]?.append(Self.price(code, point: "conflict", amount: "8.99", date: changeDate))
                }
                return try schedule([code])
            }
            return try schedule(prices.keys.sorted())
        case "/v1/subscriptionPriceChangePreviews":
            previews += 1
            #expect(ids["subscription"] == "sub")
            let input = attributes["proposedChanges"] as! [Object]
            let results = input.map { entry -> [String: String] in
                let change = scenario == "decrease" ? "DECREASE_NOT_PRESERVABLE" : "INCREASE_PRESERVABLE"
                return ["territoryId": entry["territoryId"] as! String, "changeType": change]
            }
            return try response(["id": "preview", "type": "subscriptionPriceChangePreviews",
                                 "attributes": ["changeResults": scenario == "incomplete" ? [] : results]] as Object)
        case "/v1/subscriptionPrices":
            let code = try #require(ids["territory"])
            let id = try #require(ids["subscriptionPricePoint"])
            #expect(ids["subscription"] == "sub" && attributes["planType"] as? String == "UPFRONT")
            let date = attributes["startDate"] as? String
            let preserve = attributes["preserveCurrentPrice"] as? Bool
            if prices[code] != nil {
                #expect(date == changeDate)
                #expect(preserve == (scenario != "decrease"))
            } else {
                #expect(date == nil && preserve == nil)
            }
            posted.append(code)
            let amount = ["cad": "5.99", "override": "480", "base": "4.99"][id]!
            let row = Self.price(code, point: id, amount: amount, date: date, preserve: scenario == "mismatch" ? false : preserve)
            prices[code, default: []].append(row)
            if scenario == "timeout", posted.count == 1 { throw URLError(.timedOut) }
            return try response(row)
        default:
            Issue.record("Unexpected subscription request")
            return try jsonResponse(["errors": []], status: 400)
        }
    }
}

private let preview = ReleaseExecutionOptions(mode: .dryRun)

@Test
func monthlySubscriptionCreationAndRegionalSetupAreSeparateAndRepeatable() async throws {
    let store = SubscriptionStore("new")
    let automation = ReleaseAutomation(api: testAPI(transport: store))
    let data = try configuration(pricing: [
        "baseTerritory": "USA", "basePrice": "4.99", "overrides": ["JPN": "480"],
    ], availability: ["USA", "JPN", "CAN"], locales: true)
    let lookup = AppLookup.appID("app")
    let creation = try await automation.createSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(creation.actions.filter { $0.kind == .create }.count == 2)
    #expect(await store.writes.isEmpty)
    _ = try await automation.createSubscription(appLookup: lookup, configuration: data,
                                                options: .init(mode: .apply, planToken: creation.token))
    #expect(await store.writes == ["/v1/subscriptionGroups", "/v1/subscriptions"])
    let repeated = try await automation.createSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(!repeated.hasChanges)
    let plan = try await automation.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(plan.actions.contains { $0.locale == "JPN" && $0.desiredValue?.contains("JPY 480 point=override") == true })
    #expect(plan.actions.contains { $0.locale == "CAN" && $0.desiredValue?.contains("CAD 5.99 point=cad") == true })
    let result = try await automation.syncSubscription(appLookup: lookup, configuration: data,
                                                       options: .init(mode: .apply, planToken: plan.token))
    #expect(result.actions.contains { $0.kind == .verify })
    #expect(result.actions.contains { $0.field == "MISSING_METADATA" })
    #expect(await store.posted == ["CAN", "JPN", "USA"])
    let unchanged = try await automation.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(!unchanged.hasChanges)
    #expect(!unchanged.actions.contains { $0.kind == .unsupported })
}

@Test(arguments: ["conflict", "missing", "incomplete", "race", "mismatch", "decrease", "stale"])
func monthlySubscriptionBlocksUnsafePlansAndDetectsFailedVerification(scenario: String) async throws {
    let store = SubscriptionStore(scenario)
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = try scheduled()
    let lookup = AppLookup.appID("app")
    if ["missing", "incomplete"].contains(scenario) {
        await #expect(throws: (any Error).self) {
            try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
        }
    } else {
        let plan = try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
        #expect(await store.writes.isEmpty)
        let blocked = plan.actions.contains { $0.kind == .unsupported }
        #expect(blocked == (scenario == "conflict" || scenario == "decrease"))
        let token = scenario == "stale" ? "stale" : plan.token
        await #expect(throws: (any Error).self) {
            try await api.syncSubscription(appLookup: lookup, configuration: data,
                                           options: .init(mode: .apply, allowDestructive: true, planToken: token))
        }
    }
    #expect(await store.writes.count == (scenario == "mismatch" ? 1 : 0))
}

@Test
func monthlySubscriptionTimeoutResumesOnlyUnscheduledTerritories() async throws {
    let store = SubscriptionStore("timeout")
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = try scheduled()
    let lookup = AppLookup.appID("app")
    let plan = try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(await store.previews == 1)
    await #expect(throws: ApogeeError.self) {
        try await api.syncSubscription(appLookup: lookup, configuration: data, options: .init(mode: .apply, planToken: plan.token))
    }
    #expect(await store.posted == ["CAN"])
    let retry = try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(retry.actions.contains { $0.locale == "CAN" && $0.kind == .unchanged })
    #expect(retry.token != plan.token)
    _ = try await api.syncSubscription(appLookup: lookup, configuration: data, options: .init(mode: .apply, planToken: retry.token))
    #expect(await store.posted == ["CAN", "USA"])
}

@Test(arguments: ["unknown-seats", "multiseat", "tiers"])
func monthlySubscriptionRequiresSingleSeatEvidenceBeforePlanningPrices(scenario: String) async throws {
    let store = SubscriptionStore(scenario)
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = try scheduled()
    await #expect(throws: (any Error).self) {
        try await api.syncSubscription(appLookup: .appID("app"), configuration: data, options: preview)
    }
    #expect(await store.previews == 0)
    #expect(await store.writes.isEmpty)
}

@Test(arguments: ["update", "lost-custom-name"])
func monthlySubscriptionVerifiesAnOmittedCustomNameIsPreserved(scenario: String) async throws {
    let store = SubscriptionStore(scenario)
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = try configuration(extra: ["groupLocalizations": ["en-US": ["name": "Access"]]])
    let lookup = AppLookup.appID("app")
    let plan = try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    let options = ReleaseExecutionOptions(mode: .apply, planToken: plan.token)
    if scenario == "lost-custom-name" {
        await #expect(throws: (any Error).self) {
            try await api.syncSubscription(appLookup: lookup, configuration: data, options: options)
        }
    } else {
        _ = try await api.syncSubscription(appLookup: lookup, configuration: data, options: options)
    }
    #expect(await store.writes == ["/v1/subscriptionGroupLocalizations/gl"])
}

@Test(arguments: ["decrease", "update"])
func monthlySubscriptionRequiresSeparateConfirmationForDecreasesAndTerritoryRemoval(scenario: String) async throws {
    let store = SubscriptionStore(scenario)
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = try scenario == "decrease" ? scheduled(["allowDecreases": true]) : configuration(availability: ["USA"], locales: true)
    let lookup = AppLookup.appID("app")
    let plan = try await api.syncSubscription(appLookup: lookup, configuration: data, options: preview)
    #expect(plan.hasDestructiveActions)
    await #expect(throws: ApogeeError.destructiveApplyRequiresConfirmation) {
        try await api.syncSubscription(appLookup: lookup, configuration: data, options: .init(mode: .apply, planToken: plan.token))
    }
    #expect(await store.writes.isEmpty)
    _ = try await api.syncSubscription(appLookup: lookup, configuration: data,
                                       options: .init(mode: .apply, allowDestructive: true, planToken: plan.token))
    #expect(await store.writes.count == (scenario == "update" ? 3 : 2))
}

@Test(arguments: ["app", "name", "unknown", "monthly", "date", "preserve", "duplicate", "override"])
func monthlySubscriptionRejectsUnsupportedConfiguration(scenario: String) async throws {
    let store = SubscriptionStore()
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let data = switch scenario {
    case "app": try configuration(extra: ["appID": "other"])
    case "name": try configuration(extra: ["name": "Other"])
    case "unknown": try configuration(extra: ["price": "4.99"])
    case "monthly": try configuration(extra: ["planType": "MONTHLY"])
    case "date": try scheduled(["effectiveDate": "2099-02-30"])
    case "preserve": try scheduled(["preserveCurrentPrice": false])
    case "duplicate": try configuration(availability: ["USA", "USA"])
    default: try scheduled(["overrides": ["JPN": "480"]])
    }
    await #expect(throws: (any Error).self) {
        try await api.syncSubscription(appLookup: .appID("app"), configuration: data, options: preview)
    }
    #expect(await store.writes.isEmpty)
}

@Test
func monthlySubscriptionMCPAndCLIShareThePlanAndWriteGate() async throws {
    let store = SubscriptionStore()
    let api = ReleaseAutomation(api: testAPI(transport: store))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try scheduled().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let command = try SyncSubscription.parse(["--app-id", "app", "--config", file.path, "--output", "json"])
    let output = try await command.renderedOutput(automation: api, configuration: .init())
    let tools = MCPReleaseTools { _ in api }
    var arguments: [String: Value] = ["app_id": "app", "config": .string(file.path)]
    let report = try await tools.call(.init(name: "sync-subscription", arguments: arguments))
    let expected = try JSONDecoder().decode(Value.self, from: Data(output.utf8))
    #expect(report.structuredContent == expected)
    arguments["apply"] = true
    let denied = try await tools.call(.init(name: "sync-subscription", arguments: arguments))
    #expect(denied.isError == true)
    #expect(await store.writes.isEmpty)
    arguments["plan_token"] = try #require(expected.objectValue?["plan"]?.objectValue?["token"])
    let writer = MCPReleaseTools(allowApply: true) { _ in api }
    let applied = try await writer.call(.init(name: "sync-subscription", arguments: arguments))
    #expect(applied.structuredContent?.objectValue?["verification"]?.objectValue?["status"] == "performed")
    #expect(await store.posted == ["CAN", "USA"])
}
