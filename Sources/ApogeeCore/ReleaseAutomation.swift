import Foundation

/// Explicit execution mode and optional destructive-change confirmation.
///
/// Library callers must choose a mode. CLI callers default to dry-run. Destructive
/// apply requires both `allowDestructive` and a token from a prior matching dry-run.
public struct ReleaseExecutionOptions: Sendable, Hashable {
    public var mode: OperationMode
    public var allowDestructive: Bool
    public var planToken: String?
    /// Acknowledges that a replacement cannot restore the previous composition.
    ///
    /// This only enables the upload-first screenshot strategy, and only for a set with
    /// enough free capacity to hold its existing and replacement images at once. It
    /// never weakens destructive confirmation, plan tokens, or verified read-back.
    public var allowUnrecoverableReplacement: Bool

    public init(mode: OperationMode, allowDestructive: Bool = false, planToken: String? = nil) {
        self.init(mode: mode, allowDestructive: allowDestructive, planToken: planToken,
                  allowUnrecoverableReplacement: false)
    }

    public init(mode: OperationMode, allowDestructive: Bool = false, planToken: String? = nil,
                allowUnrecoverableReplacement: Bool) {
        self.mode = mode
        self.allowDestructive = allowDestructive
        self.planToken = planToken
        self.allowUnrecoverableReplacement = allowUnrecoverableReplacement
    }
}

/// Plans release operations and verifies supported writes through an injected API.
///
/// Dry-run reads remote state but never writes. Apply performs sequential requests,
/// not a transaction: earlier writes can persist if a later request or verification
/// fails or the task is cancelled. Inspect remote state and run a fresh dry-run
/// before retrying. Custom API implementations must honor ``AppStoreConnectAPI``.
public struct ReleaseAutomation: Sendable {
    private static let readyReviewState = "READY_FOR_REVIEW"
    private static let submittedReviewStates = ["WAITING_FOR_REVIEW", "IN_REVIEW", "COMPLETE"]

    private let api: any AppStoreConnectAPI
    private let metadataLoader: MetadataLoader
    private let screenshotLoader: ScreenshotLoader
    private let webhookLoader: WebhookConfigurationLoader
    private let secretEnvironment: SecretEnvironment

    public init(
        api: any AppStoreConnectAPI,
        metadataLoader: MetadataLoader = .init(),
        screenshotLoader: ScreenshotLoader = .init(),
        webhookLoader: WebhookConfigurationLoader = .init(),
        secretEnvironment: SecretEnvironment = .init()
    ) {
        self.api = api
        self.metadataLoader = metadataLoader
        self.screenshotLoader = screenshotLoader
        self.webhookLoader = webhookLoader
        self.secretEnvironment = secretEnvironment
    }

    /// Plans or applies only `release_notes.txt` changes for existing remote locales.
    ///
    /// Uses the same validation, partial-failure, and read-back rules as metadata updates.
    public func updateReleaseNotes(
        appLookup: AppLookup,
        version: String,
        metadataPath: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try await updateMetadata(
            appLookup: appLookup,
            version: version,
            metadataPath: metadataPath,
            fields: [.releaseNotes],
            platform: platform,
            options: options
        )
    }

    /// Plans or creates an absent app version for manual release, then verifies it.
    ///
    /// Existing or ambiguous versions are refused. A dry-run checks target absence,
    /// not server permission to create. The server validates version and app state.
    /// Creation is not retried automatically: a failed request or read-back may have
    /// left a remote version. Inspect release status before deciding the next step.
    public func createVersion(
        appLookup: AppLookup,
        version: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try await createVersion(appLookup: appLookup, version: version, platform: platform,
                                releasePolicy: .manual, options: options)
    }

    /// Plans or creates an absent app version with the explicitly selected publication policy.
    ///
    /// No policy or date is inherited. Scheduled dates must be in the future at planning
    /// and immediately before writing. Creation does not attach a build or submit for review.
    /// A failed create or read-back may leave a version; inspect release status before retrying.
    public func createVersion(
        appLookup: AppLookup,
        version: String,
        platform: Platform = .iOS,
        releasePolicy: VersionReleasePolicy,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try VersionSettingsPatch(releasePolicy: releasePolicy).validate()
        guard !version.isEmpty, version == version.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw VersionCreationError.invalidVersion(version)
        }
        let app = try await resolveApp(appLookup)
        let existing = try await api.appStoreVersions(appID: app.id, version: version, platform: platform)
        if existing.count > 1 {
            throw ApogeeError.appStoreVersionAmbiguous(appID: app.id, version: version, matches: existing.count)
        }
        guard existing.isEmpty else {
            throw VersionCreationError.versionAlreadyExists(appID: app.id, version: version)
        }
        var plan = ReleasePlan(
            title: "Create App Store version \(version) for \(app.id) (\(platform.rawValue))",
            actions: [
                .init(kind: .create, resource: "app/\(app.id)/appStoreVersions",
                      desiredValue: "\(version) (\(platform.rawValue)), release type \(releasePolicy.releaseType)"
                        + (releasePolicy.earliestReleaseDate.map { ", earliest release date \($0.ISO8601Format())" } ?? "")),
            ]
        ).targeting(app: app)
        guard options.mode == .apply else {
            return plan
        }
        try Task.checkCancellation()
        try VersionSettingsPatch(releasePolicy: releasePolicy).validate()
        let created = try await api.createAppStoreVersion(appID: app.id, version: version, platform: platform, releasePolicy: releasePolicy)
        guard !created.id.isEmpty else {
            throw ApogeeError.unexpectedAPIResponse("Version creation returned no resource ID. Inspect release status before retrying.")
        }
        let versions = try await api.appStoreVersions(appID: app.id, version: version, platform: platform)
        guard versions.count == 1, let readBack = versions.first,
              readBack.id == created.id, readBack.versionString == version,
              readBack.platform == platform, readBack.releaseType == releasePolicy.releaseType,
              readBack.effectiveReleaseDate == releasePolicy.earliestReleaseDate,
              readBack.state == "PREPARE_FOR_SUBMISSION" else {
            throw ApogeeError.unexpectedAPIResponse("Created version read-back did not match its identity, requested release policy, scheduled date, or preparation state. Inspect release status before retrying.")
        }
        plan.target = .init(app: app, version: readBack)
        plan.actions.append(.init(
            kind: .verify, resource: "appStoreVersion/\(readBack.id)",
            desiredValue: "version identity, \(releasePolicy.releaseType) release policy and date, and PREPARE_FOR_SUBMISSION state matched"
        ))
        return plan
    }

    /// Reads or updates explicit version settings independently of creation and submission.
    /// With an empty patch, the plan is a read-only snapshot. Apply rechecks state before
    /// writing and verifies the full effective settings through a fresh read.
    public func updateVersionSettings(
        appLookup: AppLookup, version: String, platform: Platform = .iOS,
        patch: VersionSettingsPatch = .init(), options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try patch.validate()
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let current = context.version
        try current.validateSettingsIdentity(version: version, platform: platform)
        let desiredCopyright = patch.copyright ?? current.copyright
        let desiredType = patch.releasePolicy?.releaseType ?? current.releaseType
        let desiredDate = patch.releasePolicy.map { $0.earliestReleaseDate } ?? current.effectiveReleaseDate
        let values: [(String, String?, String?)] = [
            ("copyright", current.copyright, desiredCopyright),
            ("release_type", current.releaseType, desiredType),
            ("earliest_release_date", current.effectiveReleaseDate?.ISO8601Format(), desiredDate?.ISO8601Format()),
        ]
        var plan = ReleasePlan(title: "Update version settings for \(context.app.id) \(version)", actions: values.map { field, old, desired in
            PlannedAction(kind: old == desired ? .unchanged : .update,
                          resource: "appStoreVersion/\(current.id)", field: field,
                          currentValue: old, desiredValue: desired).identifyingField(field)
        }).targeting(app: context.app, version: current)
        guard plan.hasChanges else {
            return plan
        }
        try current.validateEditableSettings()
        guard options.mode == .apply else {
            return plan
        }
        try Task.checkCancellation()
        let fresh = try await api.appStoreVersions(appID: context.app.id, version: version, platform: platform)
        guard fresh == [current] else {
            throw VersionSettingsError.remoteChanged
        }
        try patch.validate()
        try Task.checkCancellation()
        // An unchanged requested field is omitted, not rewritten.
        let changes = VersionSettingsPatch(
            copyright: desiredCopyright != current.copyright ? patch.copyright : nil,
            releasePolicy: desiredType != current.releaseType || desiredDate != current.effectiveReleaseDate ? patch.releasePolicy : nil
        )
        let updated = try await api.updateVersionSettings(id: current.id, patch: changes)
        guard updated.id == current.id else {
            throw VersionSettingsError.readBackMismatch
        }
        try Task.checkCancellation()
        let readBack = try await api.appStoreVersions(appID: context.app.id, version: version, platform: platform)
        guard readBack.count == 1, let observed = readBack.first,
              observed.id == current.id, observed.versionString == current.versionString,
              observed.platform == current.platform, observed.state == current.state,
              observed.copyright == desiredCopyright, observed.releaseType == desiredType,
              observed.effectiveReleaseDate == desiredDate else {
            throw VersionSettingsError.readBackMismatch
        }
        plan.actions.append(.init(kind: .verify, resource: "appStoreVersion/\(current.id)",
                                  desiredValue: "Version identity and effective settings matched read-back"))
        return plan
    }

    /// Reads a uniquely resolved app version, attached build, and matching review submissions.
    ///
    /// Never mutates remote resources. Unknown attributes remain unavailable in the snapshot.
    public func releaseStatus(
        appLookup: AppLookup,
        version: String,
        platform: Platform = .iOS
    ) async throws -> ReleaseStatus {
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        return try await status(for: context, platform: platform)
    }

    package func releaseStatuses(appLookup: AppLookup, version: String) async throws -> [(Platform, ReleaseStatus?)] {
        let app = try await resolveApp(appLookup)
        var results: [(Platform, ReleaseStatus?)] = []
        for platform in [Platform.iOS, .macOS, .tvOS, .visionOS] {
            try Task.checkCancellation()
            let versions = try await api.appStoreVersions(appID: app.id, version: version, platform: platform)
            guard !versions.isEmpty else {
                results.append((platform, nil))
                continue
            }
            let context = try checkedContext(app: app, versions: versions, version: version, platform: platform)
            results.append((platform, try await status(for: context, platform: platform)))
        }
        guard results.contains(where: { $0.1 != nil }) else {
            throw ApogeeError.appStoreVersionNotFound(appID: app.id, version: version)
        }
        return results
    }

    private func status(for context: ReleaseContext, platform: Platform) async throws -> ReleaseStatus {
        let build = try await api.build(versionID: context.version.id)
        let submissions = try await api.reviewSubmissions(appID: context.app.id, platform: platform)
        return .init(
            app: context.app, version: context.version, build: build,
            reviewSubmissions: submissions.filter { submission in
                submission.appStoreVersionID == context.version.id
            }
        )
    }

    /// Creates or reuses only the group and ordinary monthly product identified by the JSON configuration.
    /// Preview first. A changing apply requires the token of the matching plan.
    public func createSubscription(
        appLookup: AppLookup, configuration: Data, options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try await subscriptionWorkflow(appLookup, configuration, options).run(createOnly: true)
    }

    /// Plans or applies localized values, UPFRONT availability and regional prices for an existing product.
    /// Price changes require fresh Apple previews. Retry only after reading a fresh plan.
    public func syncSubscription(
        appLookup: AppLookup, configuration: Data, options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        try await subscriptionWorkflow(appLookup, configuration, options).run(createOnly: false)
    }

    private func subscriptionWorkflow(
        _ lookup: AppLookup, _ data: Data, _ options: ReleaseExecutionOptions
    ) async throws -> SubscriptionWorkflow {
        let config = try SubscriptionConfiguration.load(data)
        guard let generated = api as? GeneratedAppStoreConnectAPI else {
            throw SubscriptionSyncFailure("Subscription writes require the generated App Store Connect adapter.")
        }
        let app = try await resolveApp(lookup)
        guard app.id == config.appID else {
            throw SubscriptionSyncFailure("The configuration appID does not match the selected app.")
        }
        return .init(api: generated, app: app, config: config, options: options)
    }

    /// Inspects one product by exact ID across the selected app's subscription groups.
    public func subscriptionStatus(appLookup: AppLookup, productID: String) async throws -> SubscriptionStatus {
        guard productID.wholeMatch(of: #/[a-zA-Z0-9._-]+/#) != nil else {
            throw SubscriptionStatusError.invalidProductID
        }
        guard let reader = api as? any SubscriptionStatusAPI else {
            throw SubscriptionStatusError.unsupportedAdapter
        }
        let app = try await resolveApp(appLookup)
        let report = try await reader.subscriptionStatus(app: app, productID: productID)
        try Task.checkCancellation()
        return report
    }

    /// Reads the selected app's distribution settings. Failed reads never produce partial territory lists.
    public func appAvailability(appLookup: AppLookup) async throws -> AppAvailability {
        var reader = api
        if var generated = api as? GeneratedAppStoreConnectAPI {
            generated.reportsAvailabilityErrors = true
            reader = generated
        }
        do {
            let app = try await resolveApp(appLookup, using: reader)
            let report = try await reader.appAvailability(app: app)
            guard report.app.id == app.id else {
                throw AppAvailabilityError.incompleteInventory
            }
            try Task.checkCancellation()
            return report
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AppAvailabilityError {
            throw error
        } catch let error as ApogeeError {
            switch error {
            case .appStoreConnectHTTPError(_, let status):
                throw AppAvailabilityError.lookupFailed(status: status, codes: [])
            case .appStoreConnectTransportFailed, .appStoreConnectRequestFailed,
                 .appStoreConnectResponseDecodingFailed, .appStoreConnectDateDecodingFailed,
                 .appNotFound, .appAmbiguous:
                throw AppAvailabilityError.requestFailed(error)
            default:
                throw AppAvailabilityError.incompleteInventory
            }
        } catch {
            throw AppAvailabilityError.incompleteInventory
        }
    }

    /// Reads all localizations for a uniquely resolved app version without local inputs.
    ///
    /// Returns locales in sorted order, preserves nil and empty fields, and rejects
    /// ambiguous locale identities. No remote resources are created or changed.
    public func readMetadata(
        appLookup: AppLookup,
        version: String,
        platform: Platform = .iOS
    ) async throws -> MetadataSnapshot {
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let localizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
        _ = try indexedLocalizations(localizations)
        return .init(
            app: context.app,
            version: context.version,
            localizations: localizations.sorted { $0.locale < $1.locale }
        )
    }

    /// Plans selected fields or sequentially applies patches and verifies every supplied value by locale and ID.
    ///
    /// All selected local locales must already exist remotely. Nil fields are untouched;
    /// empty strings request clearing except for the required support URL. Remote
    /// editability and content rules may reject a write, and successful earlier patches
    /// are not rolled back on failure.
    public func updateMetadata(
        appLookup: AppLookup,
        version: String,
        metadataPath: String,
        fields: Set<MetadataField> = Set(MetadataField.allCases),
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        let localMetadata = try metadataLoader.load(from: metadataPath, fields: fields)

        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let remoteLocalizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
        let localizationsByLocale = try indexedLocalizations(remoteLocalizations)
        var actions: [PlannedAction] = []
        var patches: [(remote: AppStoreConnectLocalization, patch: MetadataPatch)] = []

        for metadata in localMetadata {
            guard let remote = localizationsByLocale[metadata.locale] else {
                throw ApogeeError.localizationMissing(locale: metadata.locale)
            }

            let patch = metadataPatch(local: metadata, remote: remote.metadata, fields: fields)
            if patch.isEmpty {
                actions.append(.init(
                    kind: .unchanged,
                    resource: "appStoreVersionLocalization/\(remote.id)",
                    locale: metadata.locale
                ))
            } else {
                actions.append(contentsOf: metadataActions(
                    remoteID: remote.id,
                    locale: metadata.locale,
                    local: metadata,
                    remote: remote.metadata,
                    fields: fields
                ))
                patches.append((remote: remote, patch: patch))
            }
        }

        var plan = ReleasePlan(title: "Update metadata for \(context.app.id) \(version)", actions: actions).targeting(app: context.app, version: context.version)
        guard options.mode == .apply else {
            return plan
        }

        for item in patches {
            _ = try await api.updateLocalization(id: item.remote.id, patch: item.patch)
        }

        let readBackLocalizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
        let readBackByLocale = try indexedLocalizations(readBackLocalizations)
        for local in localMetadata {
            guard let observed = readBackByLocale[local.locale], observed.id == localizationsByLocale[local.locale]?.id else {
                throw ApogeeError.unexpectedAPIResponse("Localization identity changed during read-back for \(local.locale).")
            }
            for field in fields {
                if let desired = value(field, in: local), value(field, in: observed.metadata) != desired {
                    throw ApogeeError.unexpectedAPIResponse("\(field.displayName) read-back mismatch for \(local.locale).")
                }
            }
        }
        plan.actions.append(.init(kind: .verify, resource: "appStoreVersion/\(context.version.id)", desiredValue: "metadata read-back matched"))
        return plan
    }

    /// Reads privacy-reduced feedback for a uniquely matched valid candidate build.
    /// No App Store version resource is required. This never attaches or submits a build.
    /// No artifact is contacted or written.
    public func buildFeedback(
        appLookup: AppLookup, version: String, buildVersion: String, platform: Platform = .iOS
    ) async throws -> BuildFeedback {
        try await buildFeedback(appLookup: appLookup, version: version, buildVersion: buildVersion,
                                platform: platform, export: nil)
    }

    /// Reads feedback and optionally exports its artifacts to explicit private storage.
    ///
    /// An explicit ``BuildFeedbackExport`` downloads the artifacts Apple reports for
    /// that build without overwriting existing files. Without one, no artifact is
    /// contacted or written.
    public func buildFeedback(
        appLookup: AppLookup, version: String, buildVersion: String, platform: Platform = .iOS,
        export: BuildFeedbackExport?
    ) async throws -> BuildFeedback {
        let app = try await resolveApp(appLookup)
        let build = try await candidateBuild(
            appID: app.id, version: version, buildVersion: buildVersion, platform: platform,
            invalidIdentity: BuildFeedbackError.incompleteInventory
        )
        let crashes = try await api.crashFeedback(appID: app.id, buildID: build.id)
        let screenshots = try await api.screenshotFeedback(appID: app.id, buildID: build.id)
        for entries in [crashes, screenshots] {
            guard entries.allSatisfy({ !$0.id.isEmpty && $0.buildID == build.id }),
                  Set(entries.map(\.id)).count == entries.count else {
                throw BuildFeedbackError.incompleteInventory
            }
        }
        try Task.checkCancellation()
        var feedback = BuildFeedback(app: app, version: version, platform: platform, build: build,
                                     crashes: crashes.sorted { $0.id < $1.id },
                                     screenshots: screenshots.sorted { $0.id < $1.id })
        if let export {
            let exporter = try BuildFeedbackExporter(export: export)
            // Crash log availability costs one read per submission, so it is determined
            // only here, where the operator has asked for the logs themselves.
            feedback.crashes = try await exporter.exportCrashLogs(feedback.crashes) {
                try await api.crashLogText(feedbackID: $0)
            }
            feedback.screenshots = try await exporter.export(feedback.screenshots, kind: "screenshot") {
                try await api.downloadFeedbackArtifact($0)
            }
        }
        return feedback
    }

    /// Plans or attaches a uniquely matched `VALID` build, then verifies its identity.
    ///
    /// Build lookup is scoped to the app, marketing version, and platform. Reusing the
    /// currently attached build is unchanged; acceptance remains subject to server rules.
    public func attachBuild(
        appLookup: AppLookup,
        version: String,
        buildVersion: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let build = try await candidateBuild(
            appID: context.app.id, version: version, buildVersion: buildVersion, platform: platform,
            allowMissingBuildNumber: !(api is GeneratedAppStoreConnectAPI),
            invalidIdentity: ApogeeError.unexpectedAPIResponse("The candidate build did not match the requested build number.")
        )
        let currentBuild = try await api.build(versionID: context.version.id)
        var plan = ReleasePlan(
            title: "Attach build \(buildVersion) to \(context.app.id) \(version)",
            actions: [
                .init(
                    kind: currentBuild?.id == build.id ? .unchanged : .attach,
                    resource: "appStoreVersion/\(context.version.id)/build",
                    currentValue: currentBuild?.version ?? currentBuild?.id,
                    desiredValue: build.version ?? build.id
                ),
            ]
        ).targeting(app: context.app, version: context.version)

        guard options.mode == .apply, currentBuild?.id != build.id else {
            return plan
        }

        try await api.attachBuild(versionID: context.version.id, buildID: build.id)
        let readBackBuild = try await api.build(versionID: context.version.id)
        guard readBackBuild?.id == build.id else {
            throw ApogeeError.unexpectedAPIResponse("Build read-back did not match \(build.id).")
        }

        plan.actions.append(.init(kind: .verify, resource: "appStoreVersion/\(context.version.id)/build", desiredValue: build.id))
        return plan
    }

    /// Plans or applies verified screenshot registration, replacement, and ordering.
    ///
    /// The production adapter uses Apple's Asset Library and retains shared images
    /// while replacing placements. Recovery is required for apply. See the screenshot
    /// guide for display-class migration and the active API's verification contract.
    public func updateScreenshots(
        appLookup: AppLookup,
        version: String,
        screenshotsPath: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions,
        recovery: ScreenshotRecovery? = nil
    ) async throws -> ReleasePlan {
        try await updateScreenshots(
            appLookup: appLookup, version: version, screenshotsPath: screenshotsPath,
            platform: platform, options: options, recovery: recovery, progress: nil
        )
    }

    /// Plans or applies screenshots while synchronously reporting privacy-reduced progress.
    ///
    /// The observer runs inline and must return promptly. It cannot authorize writes,
    /// replace final read-back verification, or change the returned plan or its token.
    /// Events omit file paths, upload URLs, headers, and credentials. Without an
    /// observer this behaves exactly like the original overload.
    public func updateScreenshots(
        appLookup: AppLookup,
        version: String,
        screenshotsPath: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions,
        recovery: ScreenshotRecovery? = nil,
        progress: (@Sendable (ScreenshotProgress) -> Void)?
    ) async throws -> ReleasePlan {
        if let libraryAPI = api as? any AssetLibraryAPI {
            _ = try ScreenshotFiles.load(screenshotsPath, platform: platform, assetLibrary: true)
            let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
            let localizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
            let validateVersion: @Sendable () async throws -> Void = {
                let current = try await api.appStoreVersions(appID: context.app.id, version: version, platform: platform)
                guard current.count == 1, let observed = current.first,
                      observed.id == context.version.id, observed.versionString == version, observed.platform == platform,
                      ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"].contains(observed.state ?? "") else {
                    throw ScreenshotError.remoteChanged
                }
            }
            try await validateVersion()
            return try await AssetLibraryScreenshotWorkflow(api: libraryAPI, validateVersion: validateVersion, progress: progress).run(
                app: context.app, version: context.version, platform: platform,
                localizations: localizations, path: screenshotsPath, options: options, recovery: recovery
            )
        }
        if let screenshotAPI = api as? any ScreenshotAPI {
            // Validate files before remote access. The workflow retains its own byte snapshot.
            _ = try ScreenshotFiles.load(screenshotsPath, platform: platform)
            let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
            let localizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
            let validateVersion: @Sendable () async throws -> Void = {
                let current = try await api.appStoreVersions(appID: context.app.id, version: version, platform: platform)
                guard current.count == 1, let observed = current.first,
                      observed.id == context.version.id, observed.versionString == version, observed.platform == platform,
                      ["PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED"].contains(observed.state ?? "") else {
                    throw ScreenshotError.remoteChanged
                }
            }
            try await validateVersion()
            return try await ScreenshotWorkflow(api: screenshotAPI, validateVersion: validateVersion, progress: progress).run(
                app: context.app, version: context.version, platform: platform,
                localizations: localizations, path: screenshotsPath, options: options, recovery: recovery
            )
        }
        let screenshotSets = try screenshotLoader.load(from: screenshotsPath)
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let localizations = try await api.appStoreVersionLocalizations(versionID: context.version.id)
        let locales = Set(localizations.map(\.locale))

        for screenshotSet in screenshotSets where !locales.contains(screenshotSet.locale) {
            throw ApogeeError.localizationMissing(locale: screenshotSet.locale)
        }

        let plan = ReleasePlan(
            title: "Update screenshots for \(context.app.id) \(version)",
            actions: screenshotSets.map { screenshotSet in
                .init(
                    kind: .unsupported,
                    resource: "screenshots/\(screenshotSet.displayType)",
                    locale: screenshotSet.locale,
                    desiredValue: "\(screenshotSet.files.count) file(s)"
                )
            }
        ).targeting(app: context.app, version: context.version)

        if options.mode == .apply {
            throw ApogeeError.unsupported(.screenshotUpload)
        }

        return plan
    }

    /// Plans or submits the selected version using a safely matched review draft.
    ///
    /// Unknown states, ambiguous drafts, and incomplete or additional item linkage fail
    /// closed. A partial failure can leave a created draft or item; inspect and retry
    /// from a fresh dry-run. Submission is distinct from approval and publication.
    public func submitForReview(
        appLookup: AppLookup,
        version: String,
        platform: Platform = .iOS,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        let context = try await releaseContext(appLookup: appLookup, version: version, platform: platform)
        let existingSubmissions = try await api.reviewSubmissions(appID: context.app.id, platform: platform)
        let existingSubmission = try existingReviewSubmission(
            in: existingSubmissions,
            versionID: context.version.id
        )
        let releaseTiming = PlannedAction(
            kind: .unchanged,
            resource: "appStoreVersion/\(context.version.id)/releaseTiming",
            desiredValue: "\(context.version.releaseType ?? "unknown") earliestReleaseDate=\(context.version.earliestReleaseDate?.ISO8601Format() ?? "not set")"
        )

        if let existingSubmission {
            if isSubmittedReviewState(existingSubmission.state) {
                var plan = ReleasePlan(
                    title: "Submit \(context.app.id) \(version) for review",
                    actions: [
                        releaseTiming,
                        .init(
                            kind: .unchanged,
                            resource: "reviewSubmission/\(existingSubmission.id)",
                            currentValue: existingSubmission.state,
                            desiredValue: existingSubmission.state
                        ),
                    ]
                ).targeting(app: context.app, version: context.version)

                if options.mode == .apply {
                    let readBack = try await api.reviewSubmission(id: existingSubmission.id)
                    try verifySubmittedReviewSubmission(readBack, versionID: context.version.id, expectedID: existingSubmission.id)
                    plan.actions.append(.init(
                        kind: .verify,
                        resource: "reviewSubmission/\(readBack.id)",
                        desiredValue: readBack.state
                    ))
                }

                return plan
            }

            guard existingSubmission.state == Self.readyReviewState else {
                throw ApogeeError.reviewSubmissionStateUnexpected(
                    id: existingSubmission.id,
                    state: existingSubmission.state,
                    expected: [Self.readyReviewState] + Self.submittedReviewStates
                )
            }

            try validateReviewContents(existingSubmission, versionID: context.version.id)
            try await validateSubmissionBuild(versionID: context.version.id)

            var plan = ReleasePlan(
                title: "Submit \(context.app.id) \(version) for review",
                actions: [
                    releaseTiming,
                    .init(
                        kind: .update,
                        resource: "reviewSubmission/\(existingSubmission.id).submitted",
                        currentValue: "false",
                        desiredValue: "true"
                    ),
                ]
            ).targeting(app: context.app, version: context.version)

            guard options.mode == .apply else {
                return plan
            }

            let current = try await api.reviewSubmission(id: existingSubmission.id)
            try validateReadySubmission(current, versionID: context.version.id, expectedID: existingSubmission.id)
            _ = try await api.submitReviewSubmission(id: existingSubmission.id)
            let readBack = try await api.reviewSubmission(id: existingSubmission.id)
            try verifySubmittedReviewSubmission(readBack, versionID: context.version.id, expectedID: existingSubmission.id)
            plan.actions.append(.init(
                kind: .verify,
                resource: "reviewSubmission/\(readBack.id)",
                desiredValue: readBack.state
            ))
            return plan
        }

        let emptyDrafts = existingSubmissions.filter { submission in
            submission.state == Self.readyReviewState && submission.appStoreVersionID == nil
        }
        guard emptyDrafts.count <= 1 else {
            throw ApogeeError.reviewSubmissionAmbiguous(versionID: context.version.id, matches: emptyDrafts.count)
        }
        let emptyDraft = emptyDrafts.first
        if let emptyDraft, emptyDraft.itemIDs != [] {
            throw ApogeeError.reviewSubmissionContentsUnsafe(id: emptyDraft.id)
        }
        try await validateSubmissionBuild(versionID: context.version.id)

        var plan = ReleasePlan(
            title: "Submit \(context.app.id) \(version) for review",
            actions: [
                releaseTiming,
                .init(
                    kind: emptyDraft == nil ? .create : .unchanged,
                    resource: emptyDraft.map { "reviewSubmission/\($0.id)" } ?? "reviewSubmission",
                    desiredValue: platform.rawValue
                ),
                .init(kind: .create, resource: "reviewSubmissionItem", desiredValue: "appStoreVersion/\(context.version.id)"),
                .init(kind: .update, resource: "reviewSubmission.submitted", desiredValue: "true"),
            ]
        ).targeting(app: context.app, version: context.version)

        guard options.mode == .apply else {
            return plan
        }

        let submission: AppStoreConnectReviewSubmission
        if let emptyDraft {
            submission = emptyDraft
        } else {
            submission = try await api.createReviewSubmission(appID: context.app.id, platform: platform)
        }
        let draft = try await api.reviewSubmission(id: submission.id)
        guard draft.id == submission.id, draft.state == Self.readyReviewState,
              draft.appStoreVersionID == nil, draft.itemIDs == [] else {
            throw ApogeeError.reviewSubmissionContentsUnsafe(id: submission.id)
        }
        _ = try await api.createReviewSubmissionItem(submissionID: submission.id, versionID: context.version.id)
        let prepared = try await api.reviewSubmission(id: submission.id)
        try validateReadySubmission(prepared, versionID: context.version.id, expectedID: submission.id)
        _ = try await api.submitReviewSubmission(id: submission.id)
        let readBack = try await api.reviewSubmission(id: submission.id)
        try verifySubmittedReviewSubmission(readBack, versionID: context.version.id, expectedID: submission.id)
        plan.actions.append(.init(kind: .verify, resource: "reviewSubmission/\(readBack.id)", desiredValue: readBack.state))
        return plan
    }

    /// Reconciles the app's complete webhook list by name and verifies observable settings.
    ///
    /// Remote entries absent locally are deletions requiring destructive confirmation.
    /// Apply resolves all needed secrets before writes. Rotation cannot be read back;
    /// clear `rotateSecret` after an intended successful rotation. No rollback is attempted.
    public func syncWebhooks(
        appLookup: AppLookup,
        configPath: String,
        options: ReleaseExecutionOptions
    ) async throws -> ReleasePlan {
        let configuration = try webhookLoader.load(from: configPath)
        let app = try await resolveApp(appLookup)
        let remoteWebhooks = try await api.webhooks(appID: app.id)
        let remoteByName = try uniqueWebhooksByName(remoteWebhooks, source: "App Store Connect")
        let desiredByName = try uniqueWebhooksByName(configuration.webhooks, source: "desired configuration")
        let desiredWebhooks = configuration.webhooks.sorted { $0.name < $1.name }
        let orderedRemoteWebhooks = remoteWebhooks.sorted(by: remoteWebhookComesBefore)
        var actions: [PlannedAction] = []

        for desired in desiredWebhooks {
            if let remote = remoteByName[desired.name] {
                if webhookNeedsUpdate(remote: remote, desired: desired) {
                    actions.append(.init(
                        kind: .update,
                        resource: "webhook/\(remote.id)",
                        currentValue: webhookSummary(remote),
                        desiredValue: webhookSummary(desired)
                    ))
                } else {
                    actions.append(.init(kind: .unchanged, resource: "webhook/\(remote.id)", desiredValue: desired.name))
                }
            } else {
                actions.append(.init(kind: .create, resource: "webhook", desiredValue: webhookSummary(desired)))
            }
        }

        for remote in orderedRemoteWebhooks where desiredByName[remote.name] == nil {
            actions.append(.init(
                kind: .delete,
                resource: "webhook/\(remote.id)",
                currentValue: webhookSummary(remote),
                isDestructive: true
            ))
        }

        let plan = ReleasePlan(title: "Sync webhooks for \(app.id)", actions: actions).targeting(app: app)
        try validateDestructiveGate(plan: plan, options: options)

        guard options.mode == .apply else {
            return plan
        }

        var secrets: [String: String] = [:]
        for desired in desiredWebhooks where remoteByName[desired.name] == nil || desired.rotateSecret {
            secrets[desired.name] = try secretEnvironment.secret(named: desired.secretEnvironmentVariable)
        }

        for desired in desiredWebhooks {
            if let remote = remoteByName[desired.name] {
                if webhookNeedsUpdate(remote: remote, desired: desired) {
                    let secret = secrets[desired.name]
                    _ = try await api.updateWebhook(id: remote.id, webhook: desired, secret: secret)
                }
            } else {
                guard let secret = secrets[desired.name] else {
                    throw ApogeeError.missingEnvironmentVariable(desired.secretEnvironmentVariable)
                }
                _ = try await api.createWebhook(appID: app.id, webhook: desired, secret: secret)
            }
        }

        for remote in orderedRemoteWebhooks where desiredByName[remote.name] == nil {
            try await api.deleteWebhook(id: remote.id)
        }

        let readBackWebhooks = try await api.webhooks(appID: app.id)
        try verifyWebhookSync(configuration: configuration, readBack: readBackWebhooks)
        var verifiedPlan = plan
        verifiedPlan.actions.append(.init(kind: .verify, resource: "app/\(app.id)/webhooks", desiredValue: "webhooks read-back matched"))
        return verifiedPlan
    }

    private func releaseContext(appLookup: AppLookup, version: String, platform: Platform) async throws -> ReleaseContext {
        let app = try await resolveApp(appLookup)
        let versions = try await api.appStoreVersions(appID: app.id, version: version, platform: platform)
        return try checkedContext(app: app, versions: versions, version: version, platform: platform)
    }

    private func checkedContext(
        app: AppStoreConnectApp, versions: [AppStoreConnectVersion], version: String, platform: Platform
    ) throws -> ReleaseContext {
        let appStoreVersion = try exactlyOneVersion(versions, appID: app.id, version: version)
        guard !appStoreVersion.id.isEmpty,
              appStoreVersion.versionString == nil || appStoreVersion.versionString == version,
              appStoreVersion.platform == nil || appStoreVersion.platform == platform else {
            throw ApogeeError.unexpectedAPIResponse("The version response did not match the requested release target.")
        }
        return .init(app: app, version: appStoreVersion)
    }

    package func resolveApp(_ appLookup: AppLookup, using reader: (any AppStoreConnectAPI)? = nil) async throws -> AppStoreConnectApp {
        let api = reader ?? self.api
        switch appLookup {
        case let .appID(appID):
            let app = try await api.app(id: appID)
            guard !app.id.isEmpty, app.id == appID else {
                throw ApogeeError.unexpectedAPIResponse("The returned app did not match the requested app ID.")
            }
            return app
        case let .bundleID(bundleID):
            let apps = try await api.apps(bundleID: bundleID)
            if apps.isEmpty {
                throw ApogeeError.appNotFound(bundleID: bundleID)
            }

            if apps.count > 1 {
                throw ApogeeError.appAmbiguous(bundleID: bundleID, matches: apps.count)
            }

            let app = apps[0]
            guard !app.id.isEmpty, app.bundleID == nil || app.bundleID == bundleID else {
                throw ApogeeError.unexpectedAPIResponse("The app response did not match the requested bundle ID.")
            }
            return app
        }
    }

    private func exactlyOneVersion(_ versions: [AppStoreConnectVersion], appID: String, version: String) throws -> AppStoreConnectVersion {
        if versions.isEmpty {
            throw ApogeeError.appStoreVersionNotFound(appID: appID, version: version)
        }

        if versions.count > 1 {
            throw ApogeeError.appStoreVersionAmbiguous(appID: appID, version: version, matches: versions.count)
        }

        return versions[0]
    }

    private func candidateBuild(
        appID: String, version: String, buildVersion: String, platform: Platform,
        allowMissingBuildNumber: Bool = false, invalidIdentity: any Error
    ) async throws -> AppStoreConnectBuild {
        let builds = try await api.builds(appID: appID, buildVersion: buildVersion, appStoreVersion: version, platform: platform)
        guard let build = builds.first else {
            throw ApogeeError.buildNotFound(appID: appID, buildVersion: buildVersion)
        }

        if builds.count > 1 {
            throw ApogeeError.buildAmbiguous(appID: appID, buildVersion: buildVersion, matches: builds.count)
        }

        try validateBuild(build)
        guard !build.id.isEmpty,
              build.version == buildVersion || (allowMissingBuildNumber && build.version == nil) else {
            throw invalidIdentity
        }
        return build
    }

    private func existingReviewSubmission(
        in submissions: [AppStoreConnectReviewSubmission],
        versionID: String
    ) throws -> AppStoreConnectReviewSubmission? {
        let matches = submissions.filter { submission in
            submission.appStoreVersionID == versionID
        }

        if matches.count > 1 {
            throw ApogeeError.reviewSubmissionAmbiguous(versionID: versionID, matches: matches.count)
        }

        return matches.first
    }

    private func isSubmittedReviewState(_ state: String?) -> Bool {
        guard let state else {
            return false
        }

        return Self.submittedReviewStates.contains(state)
    }

    private func validateBuild(_ build: AppStoreConnectBuild) throws {
        guard build.processingState == "VALID" else {
            throw ApogeeError.buildNotReady(id: build.id, state: build.processingState)
        }
    }

    private func validateSubmissionBuild(versionID: String) async throws {
        guard let build = try await api.build(versionID: versionID) else {
            throw ApogeeError.unexpectedAPIResponse("Attach a processed build before submitting this version for review.")
        }
        try validateBuild(build)
    }

    private func validateReviewContents(_ submission: AppStoreConnectReviewSubmission, versionID: String) throws {
        guard submission.appStoreVersionID == versionID, submission.itemIDs?.count == 1 else {
            throw ApogeeError.reviewSubmissionContentsUnsafe(id: submission.id)
        }
    }

    private func validateReadySubmission(
        _ submission: AppStoreConnectReviewSubmission,
        versionID: String,
        expectedID: String
    ) throws {
        guard submission.id == expectedID, submission.state == Self.readyReviewState else {
            throw ApogeeError.reviewSubmissionStateUnexpected(id: expectedID, state: submission.state, expected: [Self.readyReviewState])
        }
        try validateReviewContents(submission, versionID: versionID)
    }

    private func verifySubmittedReviewSubmission(
        _ submission: AppStoreConnectReviewSubmission,
        versionID: String,
        expectedID: String
    ) throws {
        guard submission.id == expectedID else {
            throw ApogeeError.unexpectedAPIResponse("Review submission identity changed during read-back.")
        }
        guard submission.appStoreVersionID == versionID else {
            throw ApogeeError.reviewSubmissionVersionMismatch(
                id: submission.id,
                expectedVersionID: versionID,
                actualVersionID: submission.appStoreVersionID
            )
        }

        guard isSubmittedReviewState(submission.state) else {
            throw ApogeeError.reviewSubmissionStateUnexpected(
                id: submission.id,
                state: submission.state,
                expected: Self.submittedReviewStates
            )
        }
        try validateReviewContents(submission, versionID: versionID)
    }

    private func metadataPatch(local: LocalizedMetadata, remote: LocalizedMetadata, fields: Set<MetadataField>) -> MetadataPatch {
        .init(
            releaseNotes: changed(local.releaseNotes, remote.releaseNotes, field: .releaseNotes, fields: fields),
            description: changed(local.description, remote.description, field: .description, fields: fields),
            keywords: changed(local.keywords, remote.keywords, field: .keywords, fields: fields),
            promotionalText: changed(local.promotionalText, remote.promotionalText, field: .promotionalText, fields: fields),
            supportURL: changed(local.supportURL, remote.supportURL, field: .supportURL, fields: fields),
            marketingURL: changed(local.marketingURL, remote.marketingURL, field: .marketingURL, fields: fields)
        )
    }

    private func changed(_ local: String?, _ remote: String?, field: MetadataField, fields: Set<MetadataField>) -> String? {
        guard fields.contains(field), let local, local != remote else {
            return nil
        }

        return local
    }

    private func metadataActions(
        remoteID: String,
        locale: String,
        local: LocalizedMetadata,
        remote: LocalizedMetadata,
        fields: Set<MetadataField>
    ) -> [PlannedAction] {
        MetadataField.allCases.compactMap { field in
            guard fields.contains(field) else {
                return nil
            }

            let current = value(field, in: remote)
            let desired = value(field, in: local)
            guard let desired, desired != current else {
                return nil
            }

            return PlannedAction(
                kind: .update,
                resource: "appStoreVersionLocalization/\(remoteID)",
                locale: locale,
                field: field.displayName,
                currentValue: current,
                desiredValue: desired
            ).identifyingField(field.rawValue)
        }
    }

    private func value(_ field: MetadataField, in metadata: LocalizedMetadata) -> String? {
        switch field {
        case .releaseNotes:
            metadata.releaseNotes
        case .description:
            metadata.description
        case .keywords:
            metadata.keywords
        case .promotionalText:
            metadata.promotionalText
        case .supportURL:
            metadata.supportURL
        case .marketingURL:
            metadata.marketingURL
        }
    }

    private func validateDestructiveGate(plan: ReleasePlan, options: ReleaseExecutionOptions) throws {
        guard options.mode == .apply, plan.hasDestructiveActions else {
            return
        }

        guard options.allowDestructive else {
            throw ApogeeError.destructiveApplyRequiresConfirmation
        }

        guard options.planToken == plan.token else {
            throw ApogeeError.applyRequiresPlanToken
        }
    }

    private func indexedLocalizations(
        _ localizations: [AppStoreConnectLocalization]
    ) throws -> [String: AppStoreConnectLocalization] {
        var ids: Set<String> = []
        var byLocale: [String: AppStoreConnectLocalization] = [:]
        for localization in localizations {
            guard !localization.id.isEmpty, !localization.locale.isEmpty,
                  ids.insert(localization.id).inserted,
                  byLocale.updateValue(localization, forKey: localization.locale) == nil else {
                throw ApogeeError.unexpectedAPIResponse("Missing or duplicate localization identity in App Store Connect response.")
            }
        }
        return byLocale
    }

    private func uniqueWebhooksByName(
        _ webhooks: [AppStoreConnectWebhook],
        source: String
    ) throws -> [String: AppStoreConnectWebhook] {
        var result: [String: AppStoreConnectWebhook] = [:]
        var ids: Set<String> = []
        for webhook in webhooks {
            guard result[webhook.name] == nil else {
                throw ApogeeError.duplicateWebhookName(webhook.name, source: source)
            }
            guard !webhook.id.isEmpty, !webhook.name.isEmpty, ids.insert(webhook.id).inserted else {
                throw ApogeeError.unexpectedAPIResponse("Missing or duplicate webhook identity in \(source).")
            }

            result[webhook.name] = webhook
        }

        return result
    }

    private func uniqueWebhooksByName(
        _ webhooks: [DesiredWebhook],
        source: String
    ) throws -> [String: DesiredWebhook] {
        var result: [String: DesiredWebhook] = [:]
        for webhook in webhooks {
            guard result[webhook.name] == nil else {
                throw ApogeeError.duplicateWebhookName(webhook.name, source: source)
            }

            result[webhook.name] = webhook
        }

        return result
    }

    private func verifyWebhookSync(
        configuration: WebhookSyncConfiguration,
        readBack: [AppStoreConnectWebhook]
    ) throws {
        let readBackByName = try uniqueWebhooksByName(readBack, source: "App Store Connect read-back")
        let desiredByName = try uniqueWebhooksByName(configuration.webhooks, source: "desired configuration")

        for desired in configuration.webhooks {
            guard let actual = readBackByName[desired.name] else {
                throw ApogeeError.unexpectedAPIResponse("Webhook \(desired.name) was missing during read-back.")
            }

            guard webhookMatches(remote: actual, desired: desired) else {
                throw ApogeeError.unexpectedAPIResponse("Webhook \(desired.name) read-back did not match desired configuration.")
            }
        }

        for actual in readBack where desiredByName[actual.name] == nil {
            throw ApogeeError.unexpectedAPIResponse("Webhook \(actual.name) still existed during read-back.")
        }
    }

    private func webhookNeedsUpdate(remote: AppStoreConnectWebhook, desired: DesiredWebhook) -> Bool {
        !webhookMatches(remote: remote, desired: desired)
            || desired.rotateSecret
    }

    private func webhookMatches(remote: AppStoreConnectWebhook, desired: DesiredWebhook) -> Bool {
        remote.url == desired.url
            && remote.enabled == desired.enabled
            && Set(remote.eventTypes) == Set(desired.eventTypes)
    }

    private func webhookSummary(_ webhook: AppStoreConnectWebhook) -> String {
        "\(webhook.name) url=\(webhookURLSummary(webhook.url)) enabled=\(webhook.enabled) events=\(webhook.eventTypes.sorted().joined(separator: ","))"
    }

    private func webhookSummary(_ webhook: DesiredWebhook) -> String {
        "\(webhook.name) url=\(webhookURLSummary(webhook.url)) enabled=\(webhook.enabled) events=\(webhook.eventTypes.sorted().joined(separator: ",")) secretEnv=\(webhook.secretEnvironmentVariable) rotateSecret=\(webhook.rotateSecret)"
    }

    private func webhookURLSummary(_ value: String) -> String {
        let fingerprint = ReleasePlan.fingerprint(of: value)
        guard
            let components = URLComponents(string: value),
            let scheme = components.scheme,
            let host = components.host
        else {
            return "<redacted-url>#\(fingerprint)"
        }

        var originComponents = URLComponents()
        originComponents.scheme = scheme
        originComponents.host = host
        originComponents.port = components.port
        let origin = originComponents.string ?? "\(scheme)://\(host)"
        return "\(origin)/<redacted>#\(fingerprint)"
    }

    private func remoteWebhookComesBefore(
        _ lhs: AppStoreConnectWebhook,
        _ rhs: AppStoreConnectWebhook
    ) -> Bool {
        if lhs.name == rhs.name {
            return lhs.id < rhs.id
        }

        return lhs.name < rhs.name
    }
}

private struct ReleaseContext: Sendable, Hashable {
    var app: AppStoreConnectApp
    var version: AppStoreConnectVersion
}
