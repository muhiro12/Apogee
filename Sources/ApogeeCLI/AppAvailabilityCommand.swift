import ApogeeCore
import ArgumentParser
import Foundation

struct AppAvailabilityCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "app-availability",
        abstract: "Read the app's configured distribution territories, independently of subscriptions."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions

    func run() async throws {
        let settings = try configurationOptions.configuration()
        print(try await renderedOutput(automation: authentication.automation(settings), configuration: settings))
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let app = try lookup.appLookup(configuration: configuration)
        let report = try await automation.appAvailability(appLookup: app)
        let available = report.territories.filter(\.value).keys.sorted()
        let unavailable = report.territories.filter { !$0.value }.keys.sorted()
        if outputOptions.output == .json {
            return try json([
                "schemaVersion": 1, "command": "app-availability", "kind": "app-availability", "mode": "read-only",
                "requestedTarget": RequestedTarget(lookup: app).object,
                "target": ["app": appObject(report.app), "version": NSNull()] as [String: Any],
                "coverage": "verified", "availableInNewTerritories": nullable(report.availableInNewTerritories),
                "availableTerritories": available, "unavailableTerritories": unavailable,
            ])
        }
        return [
            "App: " + String(reflecting: report.app.id),
            "Territory coverage: verified",
            "Available in new territories: " + (report.availableInNewTerritories.map(String.init) ?? "unknown"),
            "Available (\(available.count)): " + available.joined(separator: ", "),
            "Unavailable (\(unavailable.count)): " + unavailable.joined(separator: ", "),
        ].joined(separator: "\n")
    }
}
