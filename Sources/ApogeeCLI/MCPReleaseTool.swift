import ApogeeCore
import ArgumentParser
import Foundation
import MCP

struct MCPReleaseTool: Sendable {
    let tool: Tool
    private let fields: [Field]
    let run: @Sendable ([String], ApogeeConfiguration, MCPReleaseTools.Automation) async throws -> String

    static func operations(configuration: ApogeeConfiguration?, allowApply: Bool) -> [Self] {
        let lookup: [Field] = configuration?.defaultLookup == nil ? [
            .init("app_id", "App Store Connect resource ID. Supply exactly one of app_id and bundle_id."),
            .init("bundle_id", "Application bundle identifier. Supply exactly one of app_id and bundle_id."),
        ] : []
        let version = lookup + [
            .init("version", "App Store version string.", required: true),
            .init("platform", "App Store platform. Defaults to configuration or IOS.",
                  choices: ["IOS", "MAC_OS", "TV_OS", "VISION_OS"]),
        ]
        let build = Field("build_version", "Build number.", required: true)
        let publication: [Field] = [
            .init("release_type", "Release policy.", choices: ["MANUAL", "AFTER_APPROVAL", "SCHEDULED"]),
            .init("earliest_release_date", "Future ISO 8601 timestamp with seconds and time zone. Only for SCHEDULED."),
        ]
        let apply: [Field] = allowApply ? [
            .flag("apply", "Write the reviewed changes after explicit approval. Omit for a dry run."),
        ] : []
        let destructive: [Field] = allowApply ? [
            .flag("allow_destructive", "Allow destructive changes in a confirmed plan."),
            .init("plan_token", "Confirmation token from the matching dry run."),
        ] : []
        let metadata = Field.path("metadata_path", "Directory of localized metadata.", required: configuration == nil)
        let subscription = lookup + [.path("config", "Subscription JSON file.", required: true)] + apply
        let plan = version + apply
        let screenshots: [Field] = [
            .path("screenshots_path", "Directory of localized screenshots.", required: configuration == nil),
            .flag("progress", "Report screenshot progress on server stderr."),
        ]
        let recovery: [Field] = allowApply ? [
            .path("recovery_path", "Private recovery directory required for apply. Reuse when resuming."),
            .path("originals_path", "Original images for legacy adapters only."),
            .flag("allow_unrecoverable_replacement", "Legacy adapters only. Allow replacement without recovery."),
        ] : []
        return [
            .init(Doctor.self, lookup + [
                .path("metadata_path", "Optional directory containing locale folders."),
                .init("version", "Version for a configured {version} path."),
                .flag("check_remote", "Confirm read access to the selected app."),
            ]) { doctor, settings, automation in
                try await doctor.report(configuration: settings, sharedServer: configuration == nil,
                                        allowApply: allowApply, automation: automation)
            },
            .init(AppAvailabilityCommand.self, lookup),
            .init(SubscriptionStatusCommand.self, lookup + [
                .init("product_id", "Exact subscription product ID.", required: true),
            ]),
            .init(CreateSubscription.self, subscription + (allowApply ? [
                .init("plan_token", "Confirmation token from the matching dry run."),
            ] : [])),
            .init(SyncSubscription.self, subscription + destructive),
            .init(ReleaseStatusCommand.self, version + [
                .flag("all_platforms", "Check all supported platforms. Omit platform when enabled."),
            ]),
            .init(BuildFeedbackCommand.self, version + [build, .path("export_path", "Download artifacts to a private directory.")]),
            .init(ReadMetadata.self, version + [.path("save_to", "Write the snapshot to a new file.")]),
            .init(CreateVersion.self, plan + publication),
            .init(UpdateVersionSettings.self, plan + publication + [.init("copyright", "Omit to preserve the current value.")]),
            .init(ValidateMetadata.self, [
                metadata, .init("version", "Version for a configured {version} path."),
                .flag("release_notes_only", "Only validate release_notes.txt."),
            ]),
            .init(UpdateReleaseNotes.self, plan + [metadata]),
            .init(UpdateMetadata.self, plan + [metadata]),
            .init(AttachBuild.self, plan + [build]),
            .init(UpdateScreenshots.self, plan + screenshots + destructive + recovery),
            .init(SubmitForReview.self, plan),
            .init(SyncWebhooks.self, lookup + apply + destructive + [
                .path("config", "Complete desired webhooks JSON file.", required: configuration == nil),
            ]),
        ]
    }

    private init<Command: MCPCommandOutput>(_ command: Command.Type, _ fields: [Field]) {
        self.init(command, fields) { parsed, configuration, automation in
            try await parsed.output(configuration: configuration, automation: automation)
        }
    }

    private init<Command: ParsableCommand>(
        _ command: Command.Type, _ fields: [Field],
        output: @escaping @Sendable (Command, ApogeeConfiguration, MCPReleaseTools.Automation) async throws -> String
    ) {
        self.fields = fields
        let local = command == ValidateMetadata.self
        let writes = fields.contains { ["apply", "save_to", "export_path"].contains($0.key) }
        tool = .init(
            name: command._commandName,
            description: command.configuration.abstract,
            inputSchema: [
                "type": "object",
                "properties": .object(Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0.schema) })),
                "required": .array(fields.filter(\.required).map { .string($0.key) }),
                "additionalProperties": false,
            ],
            annotations: .init(readOnlyHint: !writes, destructiveHint: fields.contains { $0.key == "apply" }, openWorldHint: !local)
        )
        run = { arguments, configuration, automation in
            let options = command == ReadMetadata.self ? arguments : arguments + ["--output=json"]
            let parsed = try Command.parse(options)
            return try await output(parsed, configuration, automation)
        }
    }

    func options(for arguments: [String: Value]) throws -> [String] {
        let keys = Set(fields.map(\.key))
        if let unknown = arguments.keys.first(where: { !keys.contains($0) }) {
            throw ValidationError("Unknown or disabled option \(unknown). Check the tool schema.")
        }
        let needsTarget = tool.name != "doctor" || arguments["check_remote"] == true ||
            arguments["app_id"] != nil || arguments["bundle_id"] != nil
        if needsTarget, keys.contains("app_id"), (arguments["app_id"] == nil) == (arguments["bundle_id"] == nil) {
            throw ValidationError("Supply exactly one of app_id and bundle_id.")
        }
        var options: [String] = []
        for field in fields {
            guard let value = arguments[field.key] else {
                if field.required {
                    throw ValidationError("Missing required option \(field.key).")
                }
                continue
            }
            let option = "--" + field.key.replacingOccurrences(of: "_", with: "-")
            switch (field.kind, value) {
            case (.flag, .bool(let enabled)):
                if enabled {
                    options.append(option)
                }
            case (.string, .string(let text)), (.path, .string(let text)):
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.utf8.contains(0),
                      field.choices.isEmpty || field.choices.contains(text) else {
                    throw ValidationError("Invalid value for \(field.key).")
                }
                guard field.kind != .path || text.hasPrefix("/") else {
                    throw ValidationError("Use an absolute path for \(field.key).")
                }
                // Bind the value to the option even if the value looks like a flag.
                options.append("\(option)=\(text)")
            default:
                throw ValidationError("Invalid type for \(field.key).")
            }
        }
        return options
    }

    private struct Field: Sendable {
        enum Kind {
            case string, path, flag
        }

        let key: String
        let description: String
        let kind: Kind
        let required: Bool
        let choices: [String]

        init(_ key: String, _ description: String, kind: Kind = .string, required: Bool = false, choices: [String] = []) {
            self.key = key
            self.description = description
            self.kind = kind
            self.required = required
            self.choices = choices
        }

        static func flag(_ key: String, _ description: String) -> Self {
            .init(key, description, kind: .flag)
        }

        static func path(_ key: String, _ description: String, required: Bool = false) -> Self {
            .init(key, description + " Use an absolute path.", kind: .path, required: required)
        }

        var schema: Value {
            var properties: [String: Value] = ["description": .string(description)]
            if kind == .flag {
                properties["type"] = "boolean"
                properties["default"] = false
            } else {
                properties["type"] = "string"
                properties["minLength"] = 1
                if !choices.isEmpty {
                    properties["enum"] = .array(choices.map(Value.string))
                }
            }
            return .object(properties)
        }
    }
}

private protocol MCPCommandOutput: ParsableCommand {
    func output(configuration: ApogeeConfiguration, automation: MCPReleaseTools.Automation) async throws -> String
}

private protocol MCPRemoteCommand: MCPCommandOutput {
    func renderedOutput(automation: ReleaseAutomation, configuration: ApogeeConfiguration) async throws -> String
}

extension MCPRemoteCommand {
    func output(configuration: ApogeeConfiguration, automation: MCPReleaseTools.Automation) async throws -> String {
        try await renderedOutput(automation: automation(configuration), configuration: configuration)
    }
}

extension AppAvailabilityCommand: MCPRemoteCommand {}
extension SubscriptionStatusCommand: MCPRemoteCommand {}
extension CreateSubscription: MCPRemoteCommand {}
extension SyncSubscription: MCPRemoteCommand {}
extension ReleaseStatusCommand: MCPRemoteCommand {}
extension BuildFeedbackCommand: MCPRemoteCommand {}
extension CreateVersion: MCPRemoteCommand {}
extension UpdateVersionSettings: MCPRemoteCommand {}
extension UpdateReleaseNotes: MCPRemoteCommand {}
extension UpdateMetadata: MCPRemoteCommand {}
extension AttachBuild: MCPRemoteCommand {}
extension SubmitForReview: MCPRemoteCommand {}
extension SyncWebhooks: MCPRemoteCommand {}

extension ValidateMetadata: MCPCommandOutput {
    func output(configuration: ApogeeConfiguration, automation: MCPReleaseTools.Automation) async throws -> String {
        try renderedOutput(configuration: configuration)
    }
}

extension ReadMetadata: MCPCommandOutput {
    func output(configuration: ApogeeConfiguration, automation: MCPReleaseTools.Automation) async throws -> String {
        let data = try await snapshotData(automation: automation(configuration), configuration: configuration)
        return String(decoding: data, as: UTF8.self)
    }
}

extension UpdateScreenshots: MCPCommandOutput {
    func output(configuration: ApogeeConfiguration, automation: MCPReleaseTools.Automation) async throws -> String {
        try await renderedOutput(automation: automation(configuration), configuration: configuration)
    }
}
