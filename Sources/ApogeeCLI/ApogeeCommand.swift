import ArgumentParser
import Foundation
import ApogeeCore

@main
struct ApogeeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apogee",
        abstract: "Automate App Store Connect release operations with dry-run plans by default.",
        discussion: "Run apogee --version to identify the installed build.",
        subcommands: [
            ReleaseStatusCommand.self,
            AppAvailabilityCommand.self,
            SubscriptionStatusCommand.self,
            CreateSubscription.self,
            SyncSubscription.self,
            BuildFeedbackCommand.self,
            ReadMetadata.self,
            CreateVersion.self,
            UpdateVersionSettings.self,
            ValidateMetadata.self,
            UpdateReleaseNotes.self,
            UpdateMetadata.self,
            AttachBuild.self,
            UpdateScreenshots.self,
            SubmitForReview.self,
            SyncWebhooks.self,
            Doctor.self,
            MCPCommand.self,
        ]
    )

    // A root @Flag consumes the subcommands' existing --version <store-version>.
    static func main() async {
        if CommandLine.arguments.dropFirst().elementsEqual(["--version"]) {
            print(BuildInfo.version)
        } else {
            await main(nil)
        }
    }
}

struct ReleaseStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "release-status",
        abstract: "Read version state, release timing, the attached build, and review status."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions
    @Option(help: "Target App Store version string.")
    var version: String
    @Option(help: "App Store platform.")
    var platform: PlatformArgument?
    @Flag(help: "Read this version on all supported platforms, ignoring the configured default.")
    var allPlatforms = false

    func validate() throws {
        if allPlatforms && platform != nil {
            throw ValidationError("Use either --platform or --all-platforms.")
        }
    }

    func run() async throws {
        let configuration = try configurationOptions.configuration()
        let automation = try authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let app = try lookup.appLookup(configuration: configuration)
        if allPlatforms {
            let statuses = try await automation.releaseStatuses(appLookup: app, version: version)
            return try outputOptions.render(statuses, lookup: app, version: version)
        }
        let selected = platform?.platform ?? configuration.defaultPlatform ?? .iOS
        let status = try await automation.releaseStatus(appLookup: app, version: version, platform: selected)
        return try outputOptions.render(status, requestedTarget: .init(lookup: app, version: version, platform: selected))
    }
}

struct ValidateMetadata: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "validate-metadata",
        abstract: "Validate local metadata files without credentials or network access."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @Option(name: .customLong("metadata-path"), help: "Path to AppStore/Metadata.")
    var metadataPath: String?
    @Option(help: "Explicit version for a configured {version} directory.")
    var version: String?
    @Flag(help: "Validate only release_notes.txt files.")
    var releaseNotesOnly = false

    func run() throws {
        print(try renderedOutput(configuration: configurationOptions.configuration()))
    }

    func renderedOutput(configuration: ApogeeConfiguration) throws -> String {
        let metadata = try MetadataLoader().load(
            from: metadataPath ?? configuration.metadataDirectory(version: version),
            fields: releaseNotesOnly ? [.releaseNotes] : Set(MetadataField.allCases)
        )
        let plan = ReleasePlan(title: "Local metadata validation", actions: metadata.map { metadata in
            .init(kind: .verify, resource: "metadata", locale: metadata.locale, desiredValue: "UTF-8 files are readable")
        })
        return try outputOptions.render(plan, command: "validate-metadata", mode: .local)
    }
}

struct UpdateReleaseNotes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-release-notes",
        abstract: "Update localized What's New text for an existing App Store version."
    )

    @OptionGroup var release: ReleaseOptions

    @Option(name: .customLong("metadata-path"), help: "Path to AppStore/Metadata.")
    var metadataPath: String?

    func run() async throws {
        let configuration = try release.configuration()
        let automation = try release.authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let plan = try await automation.updateReleaseNotes(
            appLookup: try release.appLookup(configuration: configuration),
            version: release.version,
            metadataPath: try metadataPath.nonEmpty ?? configuration.metadataDirectory(version: release.version),
            platform: release.platform(configuration: configuration),
            options: try release.executionOptions()
        )
        return try release.render(plan, command: "update-release-notes", configuration: configuration)
    }
}

struct UpdateMetadata: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-metadata",
        abstract: "Update localized description, keywords, promotional text, What's New text, support URL, and marketing URL."
    )

    @OptionGroup var release: ReleaseOptions

    @Option(name: .customLong("metadata-path"), help: "Path to AppStore/Metadata.")
    var metadataPath: String?

    func run() async throws {
        let configuration = try release.configuration()
        let automation = try release.authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let plan = try await automation.updateMetadata(
            appLookup: try release.appLookup(configuration: configuration),
            version: release.version,
            metadataPath: try metadataPath.nonEmpty ?? configuration.metadataDirectory(version: release.version),
            platform: release.platform(configuration: configuration),
            options: try release.executionOptions()
        )
        return try release.render(plan, command: "update-metadata", configuration: configuration)
    }
}

struct AttachBuild: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "attach-build",
        abstract: "Attach an existing build to an App Store version."
    )

    @OptionGroup var release: ReleaseOptions

    @Option(name: .customLong("build-version"), help: "Build train version to attach.")
    var buildVersion: String

    func run() async throws {
        let configuration = try release.configuration()
        let automation = try release.authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let plan = try await automation.attachBuild(
            appLookup: try release.appLookup(configuration: configuration),
            version: release.version,
            buildVersion: buildVersion,
            platform: release.platform(configuration: configuration),
            options: try release.executionOptions()
        )
        return try release.render(plan, command: "attach-build", configuration: configuration)
    }
}

struct UpdateScreenshots: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-screenshots",
        abstract: "Plan or apply verified localized screenshots with private recovery records."
    )

    @OptionGroup var release: ReleaseOptions

    @Option(name: .customLong("screenshots-path"), help: "Path to AppStore/Screenshots.")
    var screenshotsPath: String?
    @Option(help: "Private recovery directory; required for apply and reused when resuming.")
    var recoveryPath: String?
    @Option(help: "Verified original images for legacy custom adapters; not used by the production Asset Library workflow.")
    var originalsPath: String?
    @Flag(help: "Allow planned destructive screenshot changes after recovery preparation.")
    var allowDestructive = false
    @Flag(help: "Allow unrecoverable replacement for legacy custom adapters; not needed by the production Asset Library workflow.")
    var allowUnrecoverableReplacement = false
    @Option(help: "Confirmation token from a fresh matching dry-run.")
    var planToken: String?
    @Flag(help: "Report screenshot stages and bounded processing waits to stderr; stdout keeps only the final result.")
    var progress = false

    func run() async throws {
        let configuration = try release.configuration()
        let automation = try release.authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration,
                        progressOutput: @escaping @Sendable (String) -> Void = ScreenshotProgressOutput.write) async throws -> String {
        let observer: (@Sendable (ScreenshotProgress) -> Void)? = progress ? { @Sendable event in
            progressOutput(ScreenshotProgressOutput.render(event))
        } : nil
        let plan = try await automation.updateScreenshots(
            appLookup: try release.appLookup(configuration: configuration),
            version: release.version,
            screenshotsPath: try screenshotsPath.nonEmpty ?? configuration.screenshotsDirectory(version: release.version),
            platform: release.platform(configuration: configuration),
            options: try release.mode.executionOptions(allowDestructive: allowDestructive, planToken: planToken,
                                                       allowUnrecoverableReplacement: allowUnrecoverableReplacement),
            recovery: recoveryPath.map { .init(directory: $0, originalsPath: originalsPath) },
            progress: observer
        )
        return try release.render(plan, command: "update-screenshots", configuration: configuration)
    }
}

struct SubmitForReview: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "submit-for-review",
        abstract: "Create and submit an App Store review submission for an existing version."
    )

    @OptionGroup var release: ReleaseOptions

    func run() async throws {
        let configuration = try release.configuration()
        let automation = try release.authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let plan = try await automation.submitForReview(
            appLookup: try release.appLookup(configuration: configuration),
            version: release.version,
            platform: release.platform(configuration: configuration),
            options: try release.executionOptions()
        )
        return try release.render(plan, command: "submit-for-review", configuration: configuration)
    }
}

struct SyncWebhooks: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync-webhooks",
        abstract: "Sync App Store Connect webhooks for an app."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var mode: ExecutionModeOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions

    @Option(help: "Path to a webhooks JSON configuration file.")
    var config: String?

    @Flag(name: .customLong("allow-destructive"), help: "Allow destructive webhook deletions when used with --apply and --plan-token.")
    var allowDestructive = false

    @Option(name: .customLong("plan-token"), help: "Plan token printed by the previous dry-run for destructive apply operations.")
    var planToken: String?

    func run() async throws {
        let configuration = try configurationOptions.configuration()
        let automation = try authentication.automation(configuration)
        let text = try await renderedOutput(automation: automation, configuration: configuration)
        print(text)
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        let plan = try await automation.syncWebhooks(
            appLookup: try lookup.appLookup(configuration: configuration),
            configPath: config.nonEmpty ?? configuration.resolvedWebhooksPath,
            options: try mode.executionOptions(
                allowDestructive: allowDestructive,
                planToken: planToken
            )
        )
        return try outputOptions.render(
            plan, command: "sync-webhooks", mode: .init(mode.executionOptions().mode),
            requestedTarget: .init(lookup: lookup.appLookup(configuration: configuration))
        )
    }
}

struct ReleaseOptions: ParsableArguments {
    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var mode: ExecutionModeOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions

    @Option(help: "Target App Store version string.")
    var version: String

    @Option(help: "App Store platform.")
    var platform: PlatformArgument?

    func configuration() throws -> ApogeeConfiguration {
        try configurationOptions.configuration()
    }

    func appLookup(configuration: ApogeeConfiguration) throws -> AppLookup {
        try lookup.appLookup(configuration: configuration)
    }

    func platform(configuration: ApogeeConfiguration) -> Platform {
        platform?.platform ?? configuration.defaultPlatform ?? .iOS
    }

    func executionOptions() throws -> ReleaseExecutionOptions {
        try mode.executionOptions()
    }

    func render(_ plan: ReleasePlan, command: String, configuration: ApogeeConfiguration) throws -> String {
        try outputOptions.render(
            plan, command: command, mode: .init(executionOptions().mode),
            requestedTarget: .init(
                lookup: appLookup(configuration: configuration), version: version,
                platform: platform(configuration: configuration)
            )
        )
    }
}

struct AppLookupOptions: ParsableArguments {
    @Option(name: .customLong("app-id"), help: "App Store Connect app resource ID. Takes priority over --bundle-id.")
    var appID: String?

    @Option(name: .customLong("bundle-id"), help: "Bundle ID used to resolve the app when --app-id is omitted.")
    var bundleID: String?

    func appLookup(configuration: ApogeeConfiguration = .init()) throws -> AppLookup {
        if let appID = appID.nonEmpty {
            return .appID(appID)
        }

        if let bundleID = bundleID.nonEmpty {
            return .bundleID(bundleID)
        }

        if let lookup = configuration.defaultLookup {
            return lookup
        }

        throw ValidationError("Provide --app-id, --bundle-id, or appID/bundleID in Apogee configuration.")
    }
}

extension ApogeeConfiguration {
    var defaultLookup: AppLookup? {
        if let appID = appID.nonEmpty {
            return .appID(appID)
        }

        if let bundleID = bundleID.nonEmpty {
            return .bundleID(bundleID)
        }

        return nil
    }
}

struct ConfigurationOptions: ParsableArguments {
    @Option(name: .customLong("apogee-config"), help: "Path to Apogee JSON configuration. Defaults to apogee.json when present.")
    var apogeeConfigPath: String?

    func configuration() throws -> ApogeeConfiguration {
        try ApogeeConfiguration.loadIfPresent(path: apogeeConfigPath)
    }
}

struct ExecutionModeOptions: ParsableArguments {
    @Flag(help: "Print the plan without writing to App Store Connect. This is the default.")
    var dryRun = false

    @Flag(help: "Apply the plan to App Store Connect.")
    var apply = false

    func validate() throws {
        if dryRun && apply {
            throw ValidationError("Use either --dry-run or --apply, not both.")
        }
    }

    func executionOptions(allowDestructive: Bool = false, planToken: String? = nil,
                          allowUnrecoverableReplacement: Bool = false) throws -> ReleaseExecutionOptions {
        if dryRun && apply {
            throw ValidationError("Use either --dry-run or --apply, not both.")
        }

        return .init(
            mode: apply ? .apply : .dryRun,
            allowDestructive: allowDestructive,
            planToken: planToken,
            allowUnrecoverableReplacement: allowUnrecoverableReplacement
        )
    }
}

enum PlatformArgument: String, ExpressibleByArgument {
    case iOS = "IOS"
    case macOS = "MAC_OS"
    case tvOS = "TV_OS"
    case visionOS = "VISION_OS"

    var platform: Platform {
        switch self {
        case .iOS:
            .iOS
        case .macOS:
            .macOS
        case .tvOS:
            .tvOS
        case .visionOS:
            .visionOS
        }
    }
}

private extension Optional where Wrapped == String {
    var nonEmpty: String? {
        guard let value = self?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }

        return value
    }
}
