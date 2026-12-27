import ApogeeCore
import ArgumentParser
import Foundation

struct BuildFeedbackCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "build-feedback",
        abstract: "Read TestFlight crash and screenshot feedback summaries for a candidate build."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions
    @Option(help: "Target marketing version string.") var version: String
    @Option(help: "Candidate build number.") var buildVersion: String
    @Option(help: "App Store platform.") var platform: PlatformArgument?
    @Option(help: "Download feedback artifacts into this private directory; existing files are never overwritten.")
    var exportPath: String?

    func run() async throws {
        let configuration = try configurationOptions.configuration()
        let automation = try authentication.automation(configuration)
        print(try await renderedOutput(automation: automation, configuration: configuration))
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let appLookup = try lookup.appLookup(configuration: configuration)
        let platform = platform?.platform ?? configuration.defaultPlatform ?? .iOS
        let feedback = try await automation.buildFeedback(
            appLookup: appLookup, version: version, buildVersion: buildVersion, platform: platform,
            export: exportPath.map { .init(directory: $0) }
        )
        return try outputOptions.render(feedback, requestedTarget: .init(lookup: appLookup, version: version, platform: platform))
    }
}
