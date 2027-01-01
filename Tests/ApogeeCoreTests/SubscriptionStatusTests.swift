import ApogeeCore
@testable import apogee
import Foundation
import Testing

private func subscriptionTransport(_ scenario: String) -> StubTransport {
    StubTransport { request, _, _ in
        #expect(request.method == .get)
        let path = request.path ?? ""
        let second = path.contains("cursor=second")
        var links = ["self": "unused"]
        let next = "https://api.appstoreconnect.apple.com" + path + "&cursor=second"
        switch path.components(separatedBy: "?")[0] {
        case "/v1/apps/app":
            return try jsonResponse(["data": ["type": "apps", "id": "app"], "links": links])
        case "/v1/apps/app/subscriptionGroups":
            if !second { links["next"] = next }
            let group = ["type": "subscriptionGroups", "id": second ? "group" : "other"]
            return try jsonResponse(["data": [group], "links": links])
        case "/v1/subscriptionGroups/other/subscriptions", "/v1/subscriptionGroups/group/subscriptions":
            #expect(path.removingPercentEncoding?.contains("filter[productId]=example.monthly") == true)
            let firstGroup = path.contains("/other/")
            if scenario == "missing" || (firstGroup && scenario != "ambiguous") {
                return try jsonResponse(["data": [], "links": links])
            }
            let attributes = [
                "productId": scenario == "wrong-product" ? "example.other" : "example.monthly",
                "subscriptionPeriod": "ONE_MONTH", "state": "MISSING_METADATA", "reviewNote": "private-sentinel",
            ]
            let groupID = scenario == "wrong-group" ? "unrelated" : (firstGroup ? "other" : "group")
            let product: [String: Any] = [
                "type": "subscriptions", "id": firstGroup ? "another" : "product", "attributes": attributes,
                "relationships": ["group": ["data": [
                    "type": "subscriptionGroups", "id": groupID,
                ]]],
            ]
            return try jsonResponse(["data": [product], "links": links])
        case "/v1/subscriptionGroups/group/subscriptionGroupLocalizations":
            return try jsonResponse(["links": links, "data": [[
                "type": "subscriptionGroupLocalizations", "id": "gl",
                "attributes": ["locale": "en-US", "customAppName": "Example"],
            ] as [String: Any]]])
        case "/v1/subscriptions/product/subscriptionLocalizations":
            return try jsonResponse(["links": links, "data": [[
                "type": "subscriptionLocalizations", "id": "pl",
                "relationships": ["subscription": ["data": [
                    "type": "subscriptions", "id": scenario == "wrong-parent" ? "another" : "product",
                ]]],
                "attributes": ["locale": "en-US", "name": "Monthly", "description": "Access for one month"],
            ] as [String: Any]]])
        case "/v1/subscriptions/product/subscriptionAvailability":
            if scenario == "unavailable" { return try jsonResponse(["errors": []], status: 404) }
            return try jsonResponse(["links": links, "data": [
                "type": "subscriptionAvailabilities", "id": "availability", "attributes": ["availableInNewTerritories": false],
            ] as [String: Any]])
        case "/v1/subscriptionAvailabilities/availability/availableTerritories":
            if !second { links["next"] = next }
            let code = second && scenario != "duplicate-territory" ? "JPN" : "USA"
            return try jsonResponse(["links": links, "data": [["type": "territories", "id": code]]])
        case "/v1/subscriptions/product/prices":
            #expect(path.contains("include=") && path.contains("territory") && path.contains("subscriptionPricePoint"))
            if second && scenario == "denied" { return try jsonResponse(["errors": []], status: 403) }
            if !second {
                var target = try #require(URLComponents(string: next))
                var items = try #require(target.queryItems)
                let index = try #require(items.firstIndex { $0.name == "include" })
                #expect(items[index].value == "territory,subscriptionPricePoint")
                items[index].value = switch scenario {
                case "missing-include": "territory"
                case "extra-include": "subscriptionPricePoint,territory,other"
                default: "subscriptionPricePoint,territory"
                }
                target.queryItems = items
                links["next"] = target.string
            }
            let point = second ? "new" : "old"
            var attributes: [String: Any] = ["planType": "UPFRONT"]
            if second {
                attributes["startDate"] = "2030-02-01"
                attributes["preserved"] = false
            }
            let price: [String: Any] = [
                "id": scenario == "duplicate-price" ? "same" : "price-" + point,
                "type": "subscriptionPrices", "attributes": attributes,
                "relationships": [
                    "territory": ["data": ["type": "territories", "id": "USA"]],
                    "subscriptionPricePoint": ["data": ["type": "subscriptionPricePoints", "id": point]],
                ],
            ]
            let included: [[String: Any]] = [
                ["type": "territories", "id": "USA", "attributes": ["currency": "USD"]],
                ["type": "subscriptionPricePoints", "id": scenario == "unlinked" ? "wrong" : point,
                 "attributes": ["customerPrice": second ? "4.990" : "2.99"],
                 "relationships": ["territory": ["data": [
                    "type": "territories", "id": scenario == "wrong-territory" ? "JPN" : "USA",
                 ]]]],
            ]
            return try jsonResponse(["links": links, "data": [price], "included": included])
        default:
            Issue.record("Unexpected subscription request")
            return try jsonResponse(["errors": []], status: 400)
        }
    }
}

@Test
func subscriptionStatusTextShowsLocalesAvailabilityAndSchedules() async throws {
    let automation = ReleaseAutomation(api: testAPI(transport: subscriptionTransport("success")))
    let command = try SubscriptionStatusCommand.parse(["--app-id", "app", "--product-id", "example.monthly"])
    let output = try await command.renderedOutput(automation: automation, configuration: .init())
    #expect(output == """
    App: "app"
    Group: "group"
    Product: example.monthly ("product")
    State: MISSING_METADATA
    Subscription period: ONE_MONTH
    Group locales: "en-US"
    Product locales: "en-US"
    Available in new territories: false
    Available (2): JPN, USA
    Price records (2):
    USA USD 2.99 plan=UPFRONT start=unknown preserved=unknown
    USA USD 4.990 plan=UPFRONT start="2030-02-01" preserved=false
    Use --output json for localized values and price point IDs.
    """)
}

@Test
func subscriptionStatusRetainsEveryScheduleAndSeparatesAvailabilityFromPrices() async throws {
    let automation = ReleaseAutomation(api: testAPI(transport: subscriptionTransport("success")))
    let command = try SubscriptionStatusCommand.parse(["--app-id", "app", "--product-id", "example.monthly", "--output", "json"])
    let output = try await command.renderedOutput(automation: automation, configuration: .init())
    #expect(!output.contains("private-sentinel"))
    let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    #expect(result["mode"] as? String == "read-only")
    let group = try #require(result["group"] as? [String: Any])
    #expect(group["id"] as? String == "group")
    let groupLocales = try #require(group["localizations"] as? [[String: Any]])
    #expect(groupLocales.first?["customAppName"] as? String == "Example")
    let product = try #require(result["subscription"] as? [String: Any])
    #expect(product["id"] as? String == "product")
    #expect(product["subscriptionPeriod"] as? String == "ONE_MONTH")
    #expect(product["state"] as? String == "MISSING_METADATA")
    let locales = try #require(product["localizations"] as? [[String: Any]])
    #expect(locales.first?["description"] as? String == "Access for one month")
    #expect(product["availableTerritories"] as? [String] == ["JPN", "USA"])
    #expect(product["availableInNewTerritories"] as? Bool == false)
    let prices = try #require(product["prices"] as? [[String: Any]])
    #expect(prices.compactMap { $0["territory"] as? String } == ["USA", "USA"])
    #expect(prices.compactMap { $0["customerPrice"] as? String } == ["2.99", "4.990"])
    #expect(prices.first?["preserved"] is NSNull)
    #expect(prices.first?["planType"] as? String == "UPFRONT")
    #expect(prices.last?["currency"] as? String == "USD")
    #expect(prices.last?["startDate"] as? String == "2030-02-01")
    #expect(prices.last?["preserved"] as? Bool == false)
    #expect(prices.last?["pricePointID"] as? String == "new")
}

@Test(arguments: [
    "missing", "ambiguous", "wrong-product", "wrong-group", "wrong-parent", "wrong-territory",
    "duplicate-territory", "duplicate-price", "unlinked",
])
func subscriptionStatusRejectsInconsistentInventory(scenario: String) async throws {
    let transport = subscriptionTransport(scenario)
    let automation = ReleaseAutomation(api: testAPI(transport: transport))
    let expected: SubscriptionStatusError = switch scenario {
    case "missing": .notFound
    case "ambiguous": .ambiguous
    default: .incompleteInventory
    }
    await #expect(throws: expected) {
        try await automation.subscriptionStatus(appLookup: .appID("app"), productID: "example.monthly")
    }
    let last = await transport.requests.last?.path?.components(separatedBy: "?").first
    let endpoint = switch scenario {
    case "wrong-parent": "subscriptionLocalizations"
    case "duplicate-territory": "availableTerritories"
    case "duplicate-price", "wrong-territory", "unlinked": "prices"
    default: "subscriptions"
    }
    #expect(last?.hasSuffix("/" + endpoint) == true)
}

@Test(arguments: ["denied", "unavailable"])
func subscriptionStatusFailsOnInaccessibleRelationships(scenario: String) async throws {
    let automation = ReleaseAutomation(api: testAPI(transport: subscriptionTransport(scenario)))
    do {
        _ = try await automation.subscriptionStatus(appLookup: .appID("app"), productID: "example.monthly")
        Issue.record("Partial inventory returned")
    } catch ApogeeError.appStoreConnectHTTPError(_, let status) {
        #expect(status == (scenario == "denied" ? 403 : 404))
    }
}

@Test(arguments: ["missing-include", "extra-include"])
func subscriptionStatusRejectsChangedPriceRelationshipsBeforeFollowingLink(scenario: String) async throws {
    let transport = subscriptionTransport(scenario)
    let automation = ReleaseAutomation(api: testAPI(transport: transport))
    await #expect(throws: ApogeeError.self) {
        try await automation.subscriptionStatus(appLookup: .appID("app"), productID: "example.monthly")
    }
    let requests = await transport.requests
    #expect(requests.filter { $0.path?.contains("/prices") == true }.count == 1)
}

@Test
func subscriptionMCPRequiresOneProductAndRejectsWritesBeforeLookup() async throws {
    let transport = subscriptionTransport("success")
    let tools = MCPReleaseTools(allowApply: true) { _ in .init(api: testAPI(transport: transport)) }
    let rejected = try await tools.call(.init(name: "subscription-status", arguments: [
        "app_id": "app", "product_id": "example.monthly", "apply": true,
    ]))
    #expect(rejected.isError == true)
    let invalid = try await tools.call(.init(name: "subscription-status", arguments: [
        "app_id": "app", "product_id": "example.monthly,example.other",
    ]))
    #expect(invalid.isError == true)
    #expect(await transport.requests.isEmpty)
    let result = try await tools.call(.init(name: "subscription-status", arguments: [
        "app_id": "app", "product_id": "example.monthly",
    ]))
    #expect(result.structuredContent?.objectValue?["subscription"]?.objectValue?["productID"] == "example.monthly")
}
