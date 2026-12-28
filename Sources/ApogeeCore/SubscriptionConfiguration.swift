import Foundation

struct SubscriptionSyncFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

struct SubscriptionConfiguration: Codable, Sendable {
    struct GroupLocale: Codable {
        let name: String
        let customAppName: String?
    }

    struct ProductLocale: Codable {
        let name: String
        let description: String
    }

    struct Availability: Codable, Equatable {
        let territories: [String]
        let availableInNewTerritories: Bool
    }

    struct Pricing: Codable {
        let baseTerritory: String
        let basePrice: String
        let overrides: [String: String]?
        let territories: [String]?
        let effectiveDate: String?
        let preserveCurrentPrice: Bool?
        let allowDecreases: Bool?
    }

    let appID: String
    let groupReferenceName: String
    let productID: String
    let name: String
    let subscriptionPeriod: String
    let planType: String
    let groupLocalizations: [String: GroupLocale]?
    let localizations: [String: ProductLocale]?
    let availability: Availability?
    let pricing: Pricing?

    static func load(_ data: Data) throws -> Self {
        // Reject misspelled settings, including a dropped territory override or date.
        guard let config = try? JSONDecoder().decode(Self.self, from: data),
              let original = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
              let encoded = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? NSDictionary,
              original == encoded else {
            throw SubscriptionSyncFailure("Invalid subscription JSON. Check required fields, types and unknown keys.")
        }
        try config.validate()
        return config
    }

    private func validate() throws {
        guard subscriptionPeriod == "ONE_MONTH", planType == "UPFRONT" else {
            throw SubscriptionSyncFailure("Only ONE_MONTH subscriptions with UPFRONT payment are supported.")
        }
        guard !appID.isEmpty, !name.isBlank, !groupReferenceName.isBlank,
              productID.wholeMatch(of: #/[a-zA-Z0-9._-]+/#) != nil else {
            throw SubscriptionSyncFailure("Provide the app ID, group reference name, product ID and subscription name.")
        }
        for (locale, value) in groupLocalizations ?? [:] {
            guard !locale.isBlank, !value.name.isBlank, value.customAppName?.isBlank != true else {
                throw SubscriptionSyncFailure("Invalid subscription group localization.")
            }
        }
        for (locale, value) in localizations ?? [:] {
            guard !locale.isBlank, !value.name.isBlank, !value.description.isBlank else {
                throw SubscriptionSyncFailure("Invalid subscription localization.")
            }
        }
        for codes in [availability?.territories, pricing?.territories].compactMap({ $0 }) {
            guard !codes.isEmpty, Set(codes).count == codes.count, codes.allSatisfy(\.isTerritory) else {
                throw SubscriptionSyncFailure("Provide distinct three-letter territory IDs. An empty list is not supported.")
            }
        }
        guard let pricing else { return }
        let overrides = pricing.overrides ?? [:]
        guard pricing.baseTerritory.isTerritory, overrides[pricing.baseTerritory] == nil,
              overrides.keys.allSatisfy(\.isTerritory),
              ([pricing.basePrice] + overrides.values).allSatisfy({ priceAmount($0) != nil }) else {
            throw SubscriptionSyncFailure("Use positive decimal price strings and distinct override territories.")
        }
        if let date = pricing.effectiveDate {
            guard validSubscriptionDate(date), pricing.preserveCurrentPrice == true else {
                throw SubscriptionSyncFailure("Scheduled prices require YYYY-MM-DD and preserveCurrentPrice set to true.")
            }
        } else if pricing.preserveCurrentPrice != nil || pricing.allowDecreases != nil {
            throw SubscriptionSyncFailure("Existing subscriber settings require an effectiveDate.")
        }
    }
}

private extension String {
    var isBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isTerritory: Bool { wholeMatch(of: #/[A-Z]{3}/#) != nil }
}

func priceAmount(_ value: String) -> Decimal? {
    guard value.utf8.count <= 38, value.wholeMatch(of: #/[0-9]+(\.[0-9]+)?/#) != nil,
          let amount = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), amount > 0 else {
        return nil
    }
    return amount
}

func validSubscriptionDate(_ value: String) -> Bool {
    guard value.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil,
          let date = try? Date.ISO8601FormatStyle().parse(value + "T00:00:00Z") else {
        return false
    }
    return date.ISO8601Format().prefix(10) == value
}
