import ApogeeCore
import ArgumentParser
import Foundation

struct SubscriptionStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "subscription-status",
        abstract: "Read an existing subscription's localizations, availability and price records."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions
    @Option(name: .customLong("product-id"), help: "Exact subscription product ID.")
    var productID: String

    func run() async throws {
        let settings = try configurationOptions.configuration()
        print(try await renderedOutput(automation: authentication.automation(settings), configuration: settings))
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let app = try lookup.appLookup(configuration: configuration)
        let status = try await automation.subscriptionStatus(appLookup: app, productID: productID)
        if outputOptions.output == .json {
            var requested = RequestedTarget(lookup: app).object
            requested["productID"] = productID
            return try json([
                "schemaVersion": 1, "command": "subscription-status", "kind": "subscription-status", "mode": "read-only",
                "requestedTarget": requested,
                "target": ["app": appObject(status.app), "version": NSNull()] as [String: Any],
                "group": [
                    "id": status.groupID, "referenceName": nullable(status.groupReferenceName),
                    "localizations": status.groupLocalizations.map(localizationObject),
                ] as [String: Any],
                "subscription": [
                    "id": status.subscriptionID, "productID": status.productID, "name": nullable(status.name),
                    "state": nullable(status.state), "subscriptionPeriod": nullable(status.subscriptionPeriod),
                    "localizations": status.localizations.map(localizationObject),
                    "availableInNewTerritories": nullable(status.availableInNewTerritories),
                    "availableTerritories": status.availableTerritories,
                    "prices": status.prices.map(priceObject),
                ] as [String: Any],
            ])
        }
        let territories = status.availableTerritories
        var lines: [String] = []
        lines.append("App: " + String(reflecting: status.app.id))
        lines.append("Group: " + String(reflecting: status.groupID))
        lines.append("Product: \(status.productID) (\(String(reflecting: status.subscriptionID)))")
        lines.append("State: " + (status.state ?? "unknown"))
        lines.append("Subscription period: " + (status.subscriptionPeriod ?? "unknown"))
        lines.append("Group locales: " + status.groupLocalizations.map { String(reflecting: $0.locale) }.joined(separator: ", "))
        lines.append("Product locales: " + status.localizations.map { String(reflecting: $0.locale) }.joined(separator: ", "))
        lines.append("Available in new territories: " + (status.availableInNewTerritories.map(String.init) ?? "unknown"))
        lines.append("Available (\(territories.count)): " + territories.joined(separator: ", "))
        lines.append("Price records (\(status.prices.count)):")
        for price in status.prices {
            let start = price.startDate.map { String(reflecting: $0) } ?? "unknown"
            let preserved = price.preserved.map(String.init) ?? "unknown"
            lines.append("\(price.territory) \(price.currency) \(price.customerPrice) " +
                         "plan=\(price.planType ?? "unknown") start=\(start) preserved=\(preserved)")
        }
        lines.append("Use --output json for localized values and price point IDs.")
        return lines.joined(separator: "\n")
    }

    private func localizationObject(_ locale: SubscriptionStatus.Localization) -> [String: Any] {
        [
            "id": locale.id, "locale": locale.locale, "name": nullable(locale.name),
            "description": nullable(locale.description), "customAppName": nullable(locale.customAppName),
            "state": nullable(locale.state),
        ]
    }

    private func priceObject(_ price: SubscriptionStatus.Price) -> [String: Any] {
        [
            "id": price.id, "territory": price.territory, "pricePointID": price.pricePointID,
            "currency": price.currency, "customerPrice": price.customerPrice, "planType": nullable(price.planType),
            "startDate": nullable(price.startDate), "preserved": nullable(price.preserved),
        ]
    }
}
