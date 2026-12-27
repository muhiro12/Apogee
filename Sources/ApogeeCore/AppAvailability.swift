import AppStoreConnectGenerated
import Foundation
import OpenAPIRuntime

/// App distribution settings observed across every territory page.
/// This is independent of subscription availability and actual storefront publication.
public struct AppAvailability: Sendable, Hashable {
    public let app: AppStoreConnectApp
    public let availableInNewTerritories: Bool?
    /// Territory identifiers mapped to Apple's explicitly returned availability flags.
    public let territories: [String: Bool]

    public init(app: AppStoreConnectApp, availableInNewTerritories: Bool?, territories: [String: Bool]) {
        self.app = app
        self.availableInNewTerritories = availableInNewTerritories
        self.territories = territories
    }
}

/// The territory set could not be established. Never interpret a failure as an empty set.
public enum AppAvailabilityError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedAdapter
    case incompleteInventory
    case requestFailed(ApogeeError)
    case lookupFailed(status: Int, codes: [String])

    public var errorDescription: String? {
        let reason: String
        switch self {
        case .unsupportedAdapter:
            reason = "The adapter does not support app availability."
        case .incompleteInventory:
            reason = "The availability response was incomplete or inconsistent."
        case .requestFailed(let failure):
            reason = failure.localizedDescription
        case .lookupFailed(let status, let codes):
            reason = "HTTP \(status)" + (codes.isEmpty ? "" : " (" + codes.joined(separator: ", ") + ")")
        }
        return "App territory coverage unverified. " + reason
    }

    static func failure(status: Int, body: HTTPBody?) async throws -> Self {
        struct Envelope: Decodable {
            struct Entry: Decodable { let code: String? }
            let errors: [Entry]
        }

        // Retain only bounded machine codes. Titles and details may echo private inputs.
        let data: Data?
        do {
            if let body {
                data = try await Data(collecting: body, upTo: 64 * 1024)
            } else {
                data = nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch URLError.cancelled {
            throw CancellationError()
        } catch {
            data = nil
        }
        var codes: [String] = []
        if let data, let envelope = try? JSONDecoder().decode(Envelope.self, from: data) {
            for entry in envelope.errors.prefix(8) {
                if let code = entry.code, code.wholeMatch(of: #/[A-Z][A-Z0-9_.-]{0,127}/#) != nil {
                    codes.append(code)
                }
            }
        }
        try Task.checkCancellation()
        return .lookupFailed(status: status, codes: codes)
    }
}

extension GeneratedAppStoreConnectAPI {
    public func appAvailability(app: AppStoreConnectApp) async throws -> AppAvailability {
        var reader = self
        reader.reportsAvailabilityErrors = true
        return try await reader.perform(operation: "app availability") {
            let output = try await reader.client().apps_appAvailabilityV2_getToOneRelated(.init(
                path: .init(id: app.id),
                query: .init(fields_lbrack_appAvailabilities_rbrack_: [.availableInNewTerritories])
            ))
            let resource = try output.ok.body.json.data
            guard !resource.id.isEmpty else {
                throw AppAvailabilityError.incompleteInventory
            }
            let records: [Components.Schemas.TerritoryAvailability] = try await reader.allPages { client in
                let page = try await client.appAvailabilitiesV2_territoryAvailabilities_getToManyRelated(.init(
                    path: .init(id: resource.id),
                    query: .init(
                        fields_lbrack_territoryAvailabilities_rbrack_: [.available, .territory],
                        limit: 200, include: [.territory]
                    )
                ))
                let response = try page.ok.body.json
                return (response.data, response.links.next, response.meta)
            }
            var identities = Set<String>()
            var territories: [String: Bool] = [:]
            for record in records {
                guard !record.id.isEmpty, identities.insert(record.id).inserted,
                      let territory = record.relationships?.territory?.data?.id,
                      territory.wholeMatch(of: #/[A-Z]{3}/#) != nil, territories[territory] == nil,
                      let available = record.attributes?.available else {
                    throw AppAvailabilityError.incompleteInventory
                }
                territories[territory] = available
            }
            return AppAvailability(app: app, availableInNewTerritories: resource.attributes?.availableInNewTerritories,
                                   territories: territories)
        }
    }
}
