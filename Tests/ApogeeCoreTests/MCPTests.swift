import ApogeeCore
@testable import apogee
import Foundation
import MCP
import Testing

@Test
func mcpClientDiscoversEveryReleaseCommandAndConfirmsAnUpdate() async throws {
    let api = FakeAppStoreConnectAPI()
    let tools = MCPReleaseTools(allowApply: true) { _ in .init(api: api) }
    let server = await tools.makeServer()
    let client = Client(name: "release-tests", version: "1")
    let pair = await InMemoryTransport.createConnectedPair()
    try await server.start(transport: pair.server)
    _ = try await client.connect(transport: pair.client)
    let catalog = try await client.listTools().tools
    let commands = ApogeeCommand.configuration.subcommands.compactMap { $0.configuration.commandName }.filter { $0 != "mcp" }
    #expect(catalog.map(\.name).sorted() == commands.sorted())
    #expect(catalog.first { $0.name == "release-status" }?.annotations.readOnlyHint == true)
    #expect(catalog.first { $0.name == "submit-for-review" }?.annotations.destructiveHint == true)
    #expect(catalog.first { $0.name == "read-metadata" }?.annotations.readOnlyHint == false)
    var arguments: [String: Value] = [
        "bundle_id": "com.example.app", "version": "1.2.3", "metadata_path": fixturePath("Metadata"),
    ]
    let plan = try await client.callTool(name: "update-release-notes", arguments: arguments)
    #expect(plan.isError == false)
    #expect(await api.updatedLocalizationIDs.isEmpty)
    arguments["apply"] = true
    let applied = try await client.callTool(name: "update-release-notes", arguments: arguments)
    #expect(applied.isError == false)
    #expect(await api.updatedLocalizationIDs == ["loc-ja"])
    await client.disconnect()
    await server.stop()
}

@Test
func mcpUsesSharedStatusSnapshotAndPlanOutputs() async throws {
    let api = FakeAppStoreConnectAPI(supportsManualCreation: true)
    let tools = MCPReleaseTools { _ in .init(api: api) }
    let target: [String: Value] = ["app_id": "app-1", "version": "1.2.3"]
    for (name, extra) in [
        ("release-status", [:]), ("read-metadata", [:]), ("submit-for-review", [:]),
        ("attach-build", ["build_version": "123"]),
        ("update-metadata", ["metadata_path": fixturePath("Metadata")]),
        ("update-screenshots", ["screenshots_path": fixturePath("Screenshots"), "progress": false]),
    ] as [(String, [String: Value])] {
        let result = try await tools.call(.init(name: name, arguments: target.merging(extra) { _, value in value }))
        let object = try #require(result.structuredContent?.objectValue, "\(name) failed: \(result.content)")
        if name == "read-metadata" {
            #expect(object["kind"] == "metadata-snapshot")
        } else {
            #expect(object["command"] == .string(name))
            #expect(object["mode"] == (name == "release-status" ? "read-only" : "dry-run"))
        }
    }
    let creation = try await tools.call(.init(name: "create-version", arguments: [
        "app_id": "app-1", "version": "2.0", "release_type": "MANUAL",
    ]))
    #expect(creation.structuredContent?.objectValue?["mode"] == "dry-run")
    #expect(await api.updatedLocalizationIDs.isEmpty)
    #expect(await api.createdReviewSubmissionIDs.isEmpty)
}

@Test
func mcpRejectsInvalidOrDisabledArgumentsBeforeLoadingCredentials() async throws {
    let tools = MCPReleaseTools { _ in
        Issue.record("Invalid call reached authentication")
        throw ApogeeError.emptyMetadata
    }
    for arguments: [String: Value] in [
        ["version": "1.0"],
        ["app_id": "one", "bundle_id": "other", "version": "1.0"],
        ["app_id": "one", "version": "1.0", "apply": true],
        ["app_id": "one", "version": "1.0", "apogee_config": "/unexpected"],
        ["app_id": "one", "version": "1.0", "platform": "OTHER"],
        ["app_id": "one", "version": 1],
        ["app_id": "one", "version": "  "],
        ["app_id": "one"],
    ] {
        let result = try await tools.call(.init(name: "submit-for-review", arguments: arguments))
        #expect(result.isError == true)
        #expect(result.structuredContent == nil)
    }
    let invalid = try await tools.call(.init(name: "read-metadata", arguments: [
        "app_id": "one", "version": "1.0", "save_to": "relative",
    ]))
    #expect(invalid.isError == true)
}

@Test
func mcpFixesConfiguredTargetAndNeverInterpretsStringValuesAsFlags() async throws {
    let api = FakeAppStoreConnectAPI()
    let tools = MCPReleaseTools(configuration: .init(bundleID: "com.example.app"), allowApply: true) { _ in .init(api: api) }
    let status = try await tools.call(.init(name: "release-status", arguments: ["version": "1.2.3"]))
    #expect(status.isError == false)
    let override = try await tools.call(.init(name: "submit-for-review", arguments: [
        "app_id": "another-app", "version": "1.2.3", "apply": true,
    ]))
    #expect(override.isError == true)
    let invalid = try await tools.call(.init(name: "submit-for-review", arguments: ["version": "1.2.3", "apply": "true"]))
    #expect(invalid.isError == true)
    let operation = try #require(MCPReleaseTool.operations(configuration: nil, allowApply: true).first { $0.tool.name == "submit-for-review" })
    let options = try operation.options(for: ["app_id": "app-1", "version": "--apply"])
    let command = try SubmitForReview.parse(options)
    #expect(command.release.version == "--apply")
    #expect(try command.release.executionOptions().mode == .dryRun)
    #expect(await api.createdReviewSubmissionIDs.isEmpty)
}

@Test
func mcpWebhookSecretsAreExplicitAndDestructivePlansMustMatch() async throws {
    let command = try MCPCommand.parse(["--allow-apply", "--webhook-secret-env", "WEBHOOK_SECRET"])
    let secrets = command.webhookSecrets(in: ["WEBHOOK_SECRET": "test-value", "OTHER": "unrelated"])
    #expect(throws: ApogeeError.missingEnvironmentVariable("OTHER")) {
        try secrets.secret(named: "OTHER")
    }
    let api = FakeAppStoreConnectAPI()
    let tools = MCPReleaseTools(allowApply: command.allowApply) { _ in .init(api: api, secretEnvironment: secrets) }
    var arguments: [String: Value] = ["app_id": "app-1", "config": fixturePath("webhooks.json")]
    let plan = try await tools.call(.init(name: "sync-webhooks", arguments: arguments))
    let token = try #require(plan.structuredContent?.objectValue?["plan"]?.objectValue?["token"])
    arguments["apply"] = true
    arguments["plan_token"] = token
    let unconfirmed = try await tools.call(.init(name: "sync-webhooks", arguments: arguments))
    #expect(unconfirmed.isError == true)
    arguments["allow_destructive"] = true
    arguments["plan_token"] = "stale"
    let stale = try await tools.call(.init(name: "sync-webhooks", arguments: arguments))
    #expect(stale.isError == true)
    #expect(await api.updatedWebhookIDs.isEmpty)
    arguments["plan_token"] = token
    let success = try await tools.call(.init(name: "sync-webhooks", arguments: arguments))
    #expect(success.structuredContent?.objectValue?["verification"]?.objectValue?["status"] == "performed")
    #expect(!String(describing: success).contains("test-value"))
}

private func fixturePath(_ name: String) -> Value {
    .string(URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AppStore/\(name)").path)
}

@Test
func mcpBuildFeedbackAndSettingsUseTheSelectedPlatform() async throws {
    let feedback = feedbackTransport()
    let reader = MCPReleaseTools { _ in .init(api: testAPI(transport: feedback)) }
    let result = try await reader.call(.init(name: "build-feedback", arguments: [
        "app_id": "app-1", "version": "2.0", "platform": "MAC_OS", "build_version": "42",
    ]))
    #expect(result.structuredContent?.objectValue?["kind"] == "build-feedback")
    #expect(!String(describing: result).contains("private-sentinel"))

    let settings = VersionSettingsTransport()
    let writer = MCPReleaseTools(allowApply: true) { _ in .init(api: testAPI(transport: settings)) }
    let updated = try await writer.call(.init(name: "update-version-settings", arguments: [
        "app_id": "app", "version": "2.0", "platform": "MAC_OS", "copyright": "2100 Example",
        "release_type": "SCHEDULED", "earliest_release_date": "2100-01-01T00:00:00Z", "apply": true,
    ]))
    #expect(updated.structuredContent?.objectValue?["verification"]?.objectValue?["status"] == "performed")
    #expect(await settings.patches.count == 1)
}

@Test
func mcpReviewSubmissionDoesNotReportSuccessAfterFailedVerification() async throws {
    let api = FakeAppStoreConnectAPI(submittedReviewState: "UNRESOLVED_ISSUES")
    let tools = MCPReleaseTools(allowApply: true) { _ in .init(api: api) }
    let result = try await tools.call(.init(name: "submit-for-review", arguments: [
        "app_id": "app-1", "version": "1.2.3", "apply": true,
    ]))
    #expect(await api.submittedReviewSubmissionIDs == ["review-1"])
    #expect(result.isError == true)
    #expect(result.structuredContent == nil)
    guard case let .text(text, _, _) = result.content.first else {
        Issue.record("Expected a review verification diagnostic.")
        return
    }
    #expect(text.contains("UNRESOLVED_ISSUES"))
    #expect(text.contains("before retrying"))
}

@Test
func doctorChecksTheFixedAppOnlyWhenRequestedAndNeverAcceptsCredentials() async throws {
    let configuration = ApogeeConfiguration(appID: "app-1", defaultPlatform: .macOS)
    let tools = MCPReleaseTools(configuration: configuration, allowApply: true) { _ in
        .init(api: FakeAppStoreConnectAPI())
    }
    let local = try await tools.call(.init(name: "doctor", arguments: ["metadata_path": fixturePath("Metadata")]))
    let diagnostics = try #require(local.structuredContent?.objectValue)
    #expect(diagnostics["mode"] == "local")
    #expect(diagnostics["target"] == .null)
    #expect(diagnostics["metadata"] == "valid")
    #expect(diagnostics["defaultPlatform"] == "MAC_OS")
    #expect(diagnostics["mcpAllowsApply"] == true)
    let remote = try await tools.call(.init(name: "doctor", arguments: ["check_remote": true]))
    #expect(remote.structuredContent?.objectValue?["target"]?.objectValue?["app"]?.objectValue?["id"] == "app-1")
    for key in ["app_id", "credentials_file", "apogee_config", "apply"] {
        let rejected = try await tools.call(.init(name: "doctor", arguments: [key: "other"]))
        #expect(rejected.isError == true)
    }
}

@Test
func sharedDoctorRequiresATargetForRemoteChecksAndAllowsOfflineDiagnosis() async throws {
    let tools = MCPReleaseTools { _ in
        throw ApogeeError.missingEnvironmentVariable("private-sentinel")
    }
    let result = try await tools.call(.init(name: "doctor", arguments: [:]))
    let report = try #require(result.structuredContent?.objectValue)
    #expect(report["credentials"] == "missing")
    #expect(report["metadata"] == "not-checked")
    #expect(report["mcpAllowsApply"] == false)
    #expect(!String(describing: result).contains("private-sentinel"))
    let invalid = try await tools.call(.init(name: "doctor", arguments: ["check_remote": true]))
    #expect(invalid.isError == true)
    #expect(!String(describing: invalid).contains("private-sentinel"))
}

@Test
func configuredMCPExpandsVersionForValidationAndPlans() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/AppStore")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: folder)
    }
    try FileManager.default.copyItem(at: root.appendingPathComponent("Metadata"), to: folder.appendingPathComponent("1.2.3"))
    let configuration = ApogeeConfiguration(appID: "app-1", metadataPath: folder.path + "/{version}")
    let api = FakeAppStoreConnectAPI()
    let tools = MCPReleaseTools(configuration: configuration) { _ in .init(api: api) }
    let missing = try await tools.call(.init(name: "validate-metadata", arguments: [:]))
    #expect(missing.isError == true)
    for name in ["validate-metadata", "update-release-notes", "update-metadata"] {
        let result = try await tools.call(.init(name: name, arguments: ["version": "1.2.3"]))
        #expect(result.isError == false)
    }
    #expect(await api.updatedLocalizationIDs.isEmpty)
}

@Test
func allPlatformsAreReadOnlyAndExcludeAnExplicitPlatform() async throws {
    let tools = MCPReleaseTools { _ in .init(api: FakeAppStoreConnectAPI()) }
    var arguments: [String: Value] = ["app_id": "app-1", "version": "1.2.3", "all_platforms": true]
    let result = try await tools.call(.init(name: "release-status", arguments: arguments))
    #expect(result.structuredContent?.objectValue?["mode"] == "read-only")
    #expect(result.structuredContent?.objectValue?["statuses"]?.arrayValue?.count == 4)
    arguments["platform"] = "IOS"
    let conflict = try await tools.call(.init(name: "release-status", arguments: arguments))
    #expect(conflict.isError == true)
}

@Test
func mcpPinsExplicitAccountAndLoadFailureUntilRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let files = FileManager.default
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
        try? files.removeItem(at: root)
    }
    let account = root.appendingPathComponent("account.json")
    let key = root.appendingPathComponent("key.p8")
    let command = try MCPCommand.parse(["--credentials-file", account.path])
    let failed = command.makeTools(configuration: nil)
    try JSONEncoder().encode([
        "keyID": "example", "issuerID": "example", "privateKeyPath": key.path,
    ]).write(to: account)
    try Data("test-key-placeholder".utf8).write(to: key)
    for url in [account, key] {
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    let loaded = command.makeTools(configuration: nil)
    try files.removeItem(at: key)
    let restarted = command.makeTools(configuration: nil)
    for (tools, expected) in [(failed, "invalid"), (loaded, "configured"), (restarted, "invalid")] {
        let result = try await tools.call(.init(name: "doctor", arguments: [:]))
        #expect(result.structuredContent?.objectValue?["credentials"] == .string(expected))
        #expect(!String(describing: result).contains(root.path))
    }
}

@Test
func remoteDoctorDoesNotRevealThePrivateKeyPath() async throws {
    let tools = MCPReleaseTools { _ in
        throw ApogeeError.missingCredentialFile("private-sentinel")
    }
    let report = try await tools.call(.init(name: "doctor", arguments: ["check_remote": true, "app_id": "app-1"]))
    #expect(report.isError == true)
    #expect(!String(describing: report).contains("private-sentinel"))
}
