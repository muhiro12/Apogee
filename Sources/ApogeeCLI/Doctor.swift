import ApogeeCore
import ArgumentParser
import Foundation

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Inspect local setup without revealing credentials. Only --check-remote contacts App Store Connect."
    )

    @OptionGroup var outputOptions: OutputOptions
    @OptionGroup var configurationOptions: ConfigurationOptions
    @OptionGroup var authentication: AuthenticationOptions
    @OptionGroup var lookup: AppLookupOptions
    @Option(help: "Explicit version for a configured {version} directory.")
    var version: String?
    @Option(help: "Directory containing metadata locale folders.")
    var metadataPath: String?
    @Flag(help: "Confirm read access to the selected app.")
    var checkRemote = false

    func run() async throws {
        let configuration = try configurationOptions.configuration()
        print(try await report(configuration: configuration, sharedServer: false, allowApply: nil) {
            try authentication.automation($0)
        })
    }

    func report(
        configuration: ApogeeConfiguration, sharedServer: Bool, allowApply: Bool?,
        automation: (ApogeeConfiguration) throws -> ReleaseAutomation
    ) async throws -> String {
        let target = try? lookup.appLookup(configuration: configuration)
        let selected: String
        switch target {
        case .appID(let id):
            selected = "app ID " + id
        case .bundleID(let bundleID):
            selected = "bundle ID " + bundleID
        case nil:
            selected = "not selected"
        }

        let credentials: String
        let remote: AppStoreConnectApp?
        if checkRemote {
            let app = try lookup.appLookup(configuration: configuration)
            let session: ReleaseAutomation
            do {
                session = try automation(configuration)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ValidationError("Cannot load team credentials. Check the selected file or environment settings.")
            }
            remote = try await session.resolveApp(app)
            credentials = "verified"
        } else {
            remote = nil
            do {
                _ = try automation(configuration)
                credentials = "configured"
            } catch is CancellationError {
                throw CancellationError()
            } catch ApogeeError.missingEnvironmentVariable {
                credentials = "missing"
            } catch {
                credentials = "invalid"
            }
        }

        let metadata: String
        var locales: [String] = []
        if sharedServer && metadataPath == nil {
            metadata = "not-checked"
        } else {
            do {
                let path = try metadataPath ?? configuration.metadataDirectory(version: version)
                locales = try MetadataLoader().load(from: path).map(\.locale)
                metadata = "valid"
            } catch ApogeeError.emptyMetadata {
                metadata = "no-matching-files"
            } catch {
                metadata = "invalid"
            }
        }
        try Task.checkCancellation()
        let source = sharedServer ? "shared" : (configuration.loadedFromFile ? "file" : "defaults")
        let platform = configuration.defaultPlatform ?? .iOS
        if outputOptions.output == .json {
            return try json([
                "schemaVersion": 1, "kind": "diagnostics", "command": "doctor",
                "mode": checkRemote ? "read-only" : "local", "apogeeVersion": BuildInfo.version,
                "configuration": source, "credentials": credentials, "defaultPlatform": platform.rawValue,
                "requestedTarget": nullable(target.map { RequestedTarget(lookup: $0).object }),
                "target": nullable(remote.map { ["app": appObject($0), "version": NSNull()] as [String: Any] }),
                "mcpAllowsApply": nullable(allowApply),
                "metadata": metadata, "locales": locales,
            ])
        }
        return [
            "Apogee " + BuildInfo.version,
            "Configuration: " + source,
            "Credentials: " + credentials,
            "Target: " + String(reflecting: selected),
            "Default platform: " + platform.rawValue,
            "Remote app: " + (remote.map { String(reflecting: $0.name ?? $0.id) } ?? "not checked"),
            "Metadata: " + metadata + (locales.isEmpty ? " (check --metadata-path and --version)" : " (\(locales.count) locales)"),
        ].joined(separator: "\n")
    }
}
