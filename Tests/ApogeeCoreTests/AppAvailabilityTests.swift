import ApogeeCore
@testable import apogee
import Foundation
import Testing

private func availabilityTransport(_ scenario: String) -> StubTransport {
    StubTransport { request, _, index in
        #expect(request.method == .get)
        let path = request.path ?? ""
        if (scenario == "missing" && index == 1) || (scenario == "denied" && index == 3) ||
            (scenario == "app-denied" && index == 0) {
            return try jsonResponse(["errors": [
                ["code": "ENTITY_ERROR.NOT_FOUND", "detail": "private-sentinel"],
                ["code": "unsafe value\nprivate-sentinel"],
            ]], status: scenario == "missing" ? 404 : 403)
        }
        if index == 0 {
            #expect(path.hasPrefix("/v1/apps/app-1"))
            return try jsonResponse(["data": ["type": "apps", "id": "app-1"], "links": ["self": "unused"]])
        }
        if index == 1 {
            #expect(path.contains("/v1/apps/app-1/appAvailabilityV2"))
            var resource: [String: Any] = ["type": "appAvailabilities", "id": "availability-1"]
            if scenario != "empty" {
                resource["attributes"] = ["availableInNewTerritories": false]
            }
            return try jsonResponse(["data": resource, "links": ["self": "unused"]])
        }
        #expect(path.contains("/v2/appAvailabilities/availability-1/territoryAvailabilities"))
        #expect(path.contains("include=territory"))
        if scenario == "empty" {
            return try jsonResponse(["data": [], "links": ["self": "unused"]])
        }
        let first = index == 2
        let code = first || scenario == "duplicate" ? "USA" : "JPN"
        var record: [String: Any] = ["type": "territoryAvailabilities", "id": "entry-\(index)"]
        if scenario != "unknown" {
            record["attributes"] = ["available": !first]
        }
        if scenario != "unlinked" {
            record["relationships"] = ["territory": ["data": ["id": code, "type": "territories"]]]
        }
        var links = ["self": "unused"]
        if first {
            links["next"] = "https://api.appstoreconnect.apple.com" + path + "&cursor=second"
        } else {
            #expect(path.contains("cursor=second"))
        }
        return try jsonResponse(["data": [record], "links": links])
    }
}

@Test(arguments: ["paginated", "empty"])
func appAvailabilitySeparatesObservedTerritoriesAndUnknownDefaults(scenario: String) async throws {
    let transport = availabilityTransport(scenario)
    let command = try AppAvailabilityCommand.parse(["--app-id", "app-1", "--output", "json"])
    let output = try await command.renderedOutput(automation: .init(api: testAPI(transport: transport)), configuration: .init())
    let result = try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    #expect(result["mode"] as? String == "read-only")
    #expect(result["coverage"] as? String == "verified")
    if scenario == "empty" {
        #expect(result["availableTerritories"] as? [String] == [])
        #expect(result["unavailableTerritories"] as? [String] == [])
        #expect(result["availableInNewTerritories"] is NSNull)
    } else {
        #expect(result["availableTerritories"] as? [String] == ["JPN"])
        #expect(result["unavailableTerritories"] as? [String] == ["USA"])
        #expect(result["availableInNewTerritories"] as? Bool == false)
    }
    #expect(await transport.requests.count == (scenario == "empty" ? 3 : 4))
}

@Test(arguments: ["missing", "denied", "app-denied", "duplicate", "unlinked", "unknown"])
func appAvailabilityNeverReportsPartialOrUnverifiedCoverage(scenario: String) async throws {
    let automation = ReleaseAutomation(api: testAPI(transport: availabilityTransport(scenario)))
    do {
        _ = try await automation.appAvailability(appLookup: .appID("app-1"))
        Issue.record("Incomplete territory coverage reported as verified")
    } catch let error as AppAvailabilityError {
        #expect(error.localizedDescription.contains("unverified"))
        #expect(!error.localizedDescription.contains("private-sentinel"))
        if ["missing", "denied", "app-denied"].contains(scenario) {
            #expect(error == .lookupFailed(status: scenario == "missing" ? 404 : 403, codes: ["ENTITY_ERROR.NOT_FOUND"]))
        } else {
            #expect(error == .incompleteInventory)
        }
    }
}

@Test
func appAvailabilityRemainsReadOnlyOnWriteEnabledMCP() async throws {
    let api = testAPI(transport: availabilityTransport("paginated"))
    let tools = MCPReleaseTools(allowApply: true) { _ in .init(api: api) }
    let rejected = try await tools.call(.init(name: "app-availability", arguments: ["app_id": "app-1", "apply": true]))
    #expect(rejected.isError == true)
    let result = try await tools.call(.init(name: "app-availability", arguments: ["app_id": "app-1"]))
    #expect(result.structuredContent?.objectValue?["availableTerritories"] == .array(["JPN"]))
}

@Test(arguments: ["network", "malformed", "cancelled-body"])
func availabilityLookupPreservesTransportDecodingAndCancellation(scenario: String) async throws {
    let transport = StubTransport { _, _, _ in
        switch scenario {
        case "network":
            throw URLError(.notConnectedToInternet)
        case "malformed":
            return try jsonResponse(["unexpected": "private-sentinel"])
        default:
            let stream = AsyncThrowingStream<ArraySlice<UInt8>, any Error> { continuation in
                continuation.finish(throwing: URLError(.cancelled))
            }
            return (.init(status: .forbidden), .init(stream, length: .unknown))
        }
    }
    let automation = ReleaseAutomation(api: testAPI(transport: transport))
    if scenario == "cancelled-body" {
        await #expect(throws: CancellationError.self) {
            try await automation.appAvailability(appLookup: .appID("app-1"))
        }
    } else {
        let failure: ApogeeError = scenario == "network"
            ? .appStoreConnectTransportFailed(operation: "app")
            : .appStoreConnectResponseDecodingFailed(operation: "app", statusCode: 200)
        await #expect(throws: AppAvailabilityError.requestFailed(failure)) {
            try await automation.appAvailability(appLookup: .appID("app-1"))
        }
    }
}
