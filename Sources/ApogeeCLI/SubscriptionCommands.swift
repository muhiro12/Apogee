import ApogeeCore
import ArgumentParser
import Foundation

struct SubscriptionOptions: ParsableArguments {
    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var lookup: AppLookupOptions
    @OptionGroup var mode: ExecutionModeOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions
    @Option(help: "Subscription JSON file for the selected app.")
    var config: String
    @Option(help: "Matching dry-run token required to apply changes.")
    var planToken: String?

    func render(
        automation: ReleaseAutomation, configuration: ApogeeConfiguration, createOnly: Bool, allowDestructive: Bool = false
    ) async throws -> String {
        let target = try lookup.appLookup(configuration: configuration)
        let execution = try mode.executionOptions(allowDestructive: allowDestructive, planToken: planToken)
        let data = try Data(contentsOf: URL(fileURLWithPath: config))
        let plan: ReleasePlan
        if createOnly {
            plan = try await automation.createSubscription(appLookup: target, configuration: data, options: execution)
        } else {
            plan = try await automation.syncSubscription(appLookup: target, configuration: data, options: execution)
        }
        return try outputOptions.render(plan, command: createOnly ? "create-subscription" : "sync-subscription",
                                        mode: .init(execution.mode), requestedTarget: .init(lookup: target))
    }
}

struct CreateSubscription: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create-subscription",
        abstract: "Create or reuse only a subscription group and monthly product. Preview sync-subscription afterward."
    )
    @OptionGroup var options: SubscriptionOptions

    func run() async throws {
        let settings = try options.configurationOptions.configuration()
        print(try await renderedOutput(automation: options.authentication.automation(settings), configuration: settings))
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        try await options.render(automation: automation, configuration: configuration, createOnly: true)
    }
}

struct SyncSubscription: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync-subscription",
        abstract: "Configure an existing monthly subscription. Preview territory prices and subscriber impact before applying."
    )
    @OptionGroup var options: SubscriptionOptions
    @Flag(help: "Confirm territory removals or price decreases affecting existing subscribers.")
    var allowDestructive = false

    func run() async throws {
        let settings = try options.configurationOptions.configuration()
        print(try await renderedOutput(automation: options.authentication.automation(settings), configuration: settings))
    }

    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String {
        try await options.render(automation: automation, configuration: configuration,
                                 createOnly: false, allowDestructive: allowDestructive)
    }
}
