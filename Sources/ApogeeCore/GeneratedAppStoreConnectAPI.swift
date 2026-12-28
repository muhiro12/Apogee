import AppStoreConnectGenerated
import Foundation
import HTTPTypes
import OpenAPIRuntime
import OpenAPIURLSession

/// The production App Store Connect adapter backed by the package-scoped generated client.
///
/// Prefer ``ReleaseAutomation`` for guarded operations. Direct mutation methods
/// write immediately. The default transport is an ephemeral URLSession without a
/// URL cache. Cancellation is preserved; other request failures use ``ApogeeError``.
public struct GeneratedAppStoreConnectAPI: AppStoreConnectAPI, ScreenshotAPI {
    private let serverURL: URL
    private let transport: any ClientTransport
    private let tokenProvider: AppStoreConnectTokenProvider
    var reportsAvailabilityErrors = false

    private static let defaultTransport: URLSessionTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        // Release plans and read-back must observe fresh state without disk caches.
        configuration.urlCache = nil
        return .init(configuration: .init(session: .init(configuration: configuration)))
    }()

    /// Creates the default uncached adapter; credentials are validated when first used.
    ///
    /// - Parameters:
    ///   - credentials: A team API key source, read and validated when first used.
    ///   - serverURL: A trusted endpoint. Requests carry authorization credentials.
    public init(
        credentials: AppStoreConnectCredentials,
        serverURL: URL = URL(string: "https://api.appstoreconnect.apple.com")!
    ) {
        self.init(credentials: credentials, serverURL: serverURL, transport: Self.defaultTransport)
    }

    /// Creates an adapter with an explicit OpenAPI runtime transport.
    ///
    /// The transport controls network and cache behavior and receives sensitive
    /// authorization data. Custom implementations need a direct dependency on
    /// `OpenAPIRuntime` (and typically `HTTPTypes`) and must not log secrets.
    ///
    /// - Parameters:
    ///   - credentials: A team API key source, read and validated when first used.
    ///   - serverURL: A trusted endpoint that receives authorization credentials.
    ///   - transport: The caller-owned network/cache implementation.
    public init(
        credentials: AppStoreConnectCredentials,
        serverURL: URL = URL(string: "https://api.appstoreconnect.apple.com")!,
        transport: any ClientTransport
    ) {
        self.serverURL = serverURL
        self.transport = transport
        tokenProvider = .init(signer: .init(credentials: credentials))
    }

    func client(nextPageURL: String? = nil, middlewares: [any ClientMiddleware] = []) -> Client {
        .init(
            serverURL: serverURL,
            configuration: .init(dateTranscoder: AppStoreConnectDateTranscoder()),
            transport: transport,
            middlewares: middlewares + [
                AppStoreConnectPageMiddleware(nextPageURL: nextPageURL),
                AppStoreConnectAuthorizationMiddleware(tokenProvider: tokenProvider, reportsAvailabilityErrors: reportsAvailabilityErrors),
            ]
        )
    }

    public func screenshotSets(localizationID: String) async throws -> [RemoteScreenshotSet] {
        try await perform(operation: "screenshotSets") {
            try await allPages { pageClient in
                let output = try await pageClient.appStoreVersionLocalizations_appScreenshotSets_getToManyRelated(.init(
                    path: .init(id: localizationID),
                    query: .init(fields_lbrack_appScreenshotSets_rbrack_: [.screenshotDisplayType, .appStoreVersionLocalization],
                                 limit: 200, include: [.appStoreVersionLocalization])
                ))
                let response = try output.ok.body.json
                let sets = try response.data.map { item -> RemoteScreenshotSet in
                    guard item.relationships?.appStoreVersionLocalization?.data?.id == localizationID else {
                        throw ApogeeError.unexpectedAPIResponse("Screenshot set parent is missing or mismatched.")
                    }
                    return try mapScreenshotSet(item)
                }
                return (sets, response.links.next, response.meta)
            }
        }
    }

    public func screenshots(setID: String) async throws -> [RemoteScreenshot] {
        try await perform(operation: "screenshots") {
            try await allPages { pageClient in
                let output = try await pageClient.appScreenshotSets_appScreenshots_getToManyRelated(.init(
                    path: .init(id: setID),
                    query: .init(fields_lbrack_appScreenshots_rbrack_: [.fileSize, .fileName, .sourceFileChecksum, .assetDeliveryState, .appScreenshotSet],
                                 limit: 200, include: [.appScreenshotSet])
                ))
                let response = try output.ok.body.json
                let items = try response.data.map { item -> RemoteScreenshot in
                    guard item.relationships?.appScreenshotSet?.data?.id == setID else {
                        throw ApogeeError.unexpectedAPIResponse("Screenshot parent is missing or mismatched.")
                    }
                    return try mapScreenshot(item)
                }
                return (items, response.links.next, response.meta)
            }
        }
    }

    public func createScreenshotSet(localizationID: String, displayType: String) async throws -> RemoteScreenshotSet {
        guard let display = Components.Schemas.ScreenshotDisplayType(rawValue: displayType) else {
            throw ScreenshotError.unsupportedDisplayType
        }
        return try await perform(operation: "createScreenshotSet") {
            let request = Components.Schemas.AppScreenshotSetCreateRequest(data: .init(
                attributes: .init(screenshotDisplayType: display),
                relationships: .init(appStoreVersionLocalization: .init(data: .init(id: localizationID, _type: .appStoreVersionLocalizations))),
                _type: .appScreenshotSets
            ))
            let output = try await client().appScreenshotSets_createInstance(.init(body: .json(request)))
            return try mapScreenshotSet(output.created.body.json.data)
        }
    }

    public func reserveScreenshot(setID: String, fileName: String, byteCount: Int) async throws -> (RemoteScreenshot, [ScreenshotUploadOperation]) {
        try await perform(operation: "reserveScreenshot") {
            let request = Components.Schemas.AppScreenshotCreateRequest(data: .init(
                attributes: .init(fileName: fileName, fileSize: byteCount),
                relationships: .init(appScreenshotSet: .init(data: .init(id: setID, _type: .appScreenshotSets))),
                _type: .appScreenshots
            ))
            let output = try await client().appScreenshots_createInstance(.init(body: .json(request)))
            let item = try output.created.body.json.data
            guard let instructions = item.attributes?.uploadOperations else {
                throw ApogeeError.unexpectedAPIResponse("Screenshot reservation has no upload instructions.")
            }
            let operations = try instructions.map { instruction -> ScreenshotUploadOperation in
                guard let method = instruction.method, let url = instruction.url,
                      let offset = instruction.offset, let length = instruction.length,
                      let fields = instruction.requestHeaders else {
                    throw ApogeeError.unexpectedAPIResponse("Screenshot upload instructions are incomplete.")
                }
                var headers: [String: String] = [:]
                for field in fields {
                    guard let name = field.name, let value = field.value,
                          !headers.keys.contains(where: { $0.lowercased() == name.lowercased() }) else {
                        throw ApogeeError.unexpectedAPIResponse("Screenshot upload headers are incomplete or duplicated.")
                    }
                    headers[name] = value
                }
                return .init(method: method, url: url, offset: offset, length: length, headers: headers)
            }
            return (try mapScreenshot(item), operations)
        }
    }

    public func uploadScreenshotPart(_ data: Data, operation: ScreenshotUploadOperation) async throws {
        try await ScreenshotUploadValidation.send(data, operation: operation)
    }

    public func commitScreenshot(id: String, checksum: String) async throws {
        try await perform(operation: "commitScreenshot") {
            let request = Components.Schemas.AppScreenshotUpdateRequest(data: .init(
                attributes: .init(sourceFileChecksum: checksum, uploaded: true), id: id, _type: .appScreenshots
            ))
            let output = try await client().appScreenshots_updateInstance(.init(path: .init(id: id), body: .json(request)))
            _ = try output.ok.body.json
        }
    }

    public func screenshot(id: String) async throws -> RemoteScreenshot {
        try await perform(operation: "screenshot") {
            let output = try await client().appScreenshots_getInstance(.init(path: .init(id: id)))
            return try mapScreenshot(output.ok.body.json.data)
        }
    }

    public func deleteScreenshot(id: String) async throws {
        try await perform(operation: "deleteScreenshot") {
            let output = try await client().appScreenshots_deleteInstance(.init(path: .init(id: id)))
            _ = try output.noContent
        }
    }

    public func orderScreenshots(setID: String, ids: [String]) async throws {
        try await perform(operation: "orderScreenshots") {
            let request = Components.Schemas.AppScreenshotSetAppScreenshotsLinkagesRequest(data: ids.map {
                .init(id: $0, _type: .appScreenshots)
            })
            let output = try await client().appScreenshotSets_appScreenshots_replaceToManyRelationship(.init(path: .init(id: setID), body: .json(request)))
            _ = try output.noContent
        }
    }

    private func mapScreenshotSet(_ item: Components.Schemas.AppScreenshotSet) throws -> RemoteScreenshotSet {
        guard !item.id.isEmpty, let display = item.attributes?.screenshotDisplayType else {
            throw ApogeeError.unexpectedAPIResponse("Screenshot set identity is incomplete.")
        }
        return .init(id: item.id, displayType: display.rawValue)
    }

    private func mapScreenshot(_ item: Components.Schemas.AppScreenshot) throws -> RemoteScreenshot {
        guard !item.id.isEmpty, let attributes = item.attributes,
              let fileName = attributes.fileName, !fileName.isEmpty,
              let byteCount = attributes.fileSize, byteCount > 0,
              let state = attributes.assetDeliveryState?.state else {
            throw ApogeeError.unexpectedAPIResponse("Screenshot identity or processing state is incomplete.")
        }
        return .init(id: item.id, fileName: fileName, byteCount: byteCount,
                     checksum: attributes.sourceFileChecksum?.lowercased(), state: state.rawValue)
    }

    public func crashFeedback(appID: String, buildID: String) async throws -> [BuildFeedbackSummary] {
        try await perform(operation: "crashFeedback") {
            let entries = try await allPages { pageClient in
                let output = try await pageClient.apps_betaFeedbackCrashSubmissions_getToManyRelated(.init(
                    path: .init(id: appID),
                    query: .init(filter_lbrack_build_rbrack_: [buildID],
                                 fields_lbrack_betaFeedbackCrashSubmissions_rbrack_: [.createdDate, .comment, .deviceModel, .osVersion, .build],
                                 limit: 200, include: [.build])
                ))
                let response = try output.ok.body.json
                let summaries = try response.data.map { entry -> BuildFeedbackSummary in
                    guard !entry.id.isEmpty, let attributes = entry.attributes,
                          entry.relationships?.build?.data?.id == buildID else {
                        throw ApogeeError.unexpectedAPIResponse("Feedback is missing attributes or does not identify the selected build.")
                    }
                    return .init(id: entry.id, buildID: buildID, createdDate: attributes.createdDate,
                                 deviceModel: attributes.deviceModel, osVersion: attributes.osVersion,
                                 hasComment: attributes.comment.map { !$0.isEmpty })
                }
                return (summaries, response.links.next, response.meta)
            }
            guard Set(entries.map(\.id)).count == entries.count else {
                throw ApogeeError.unexpectedAPIResponse("Feedback inventory contains duplicate IDs.")
            }
            return entries.sorted { $0.id < $1.id }
        }
    }

    public func screenshotFeedback(appID: String, buildID: String) async throws -> [BuildFeedbackSummary] {
        try await perform(operation: "screenshotFeedback") {
            let entries = try await allPages { pageClient in
                let output = try await pageClient.apps_betaFeedbackScreenshotSubmissions_getToManyRelated(.init(
                    path: .init(id: appID),
                    query: .init(filter_lbrack_build_rbrack_: [buildID],
                                 fields_lbrack_betaFeedbackScreenshotSubmissions_rbrack_: [.createdDate, .comment, .deviceModel, .osVersion,
                                                                                           .screenshots, .build],
                                 limit: 200, include: [.build])
                ))
                let response = try output.ok.body.json
                let summaries = try response.data.map { entry -> BuildFeedbackSummary in
                    guard !entry.id.isEmpty, let attributes = entry.attributes,
                          entry.relationships?.build?.data?.id == buildID else {
                        throw ApogeeError.unexpectedAPIResponse("Feedback is missing attributes or does not identify the selected build.")
                    }
                    // An omitted screenshot list stays unknown; a listed image must carry its location.
                    let artifacts = try attributes.screenshots?.map { image -> BuildFeedbackArtifact in
                        guard let url = image.url, !url.isEmpty else {
                            throw ApogeeError.unexpectedAPIResponse("Feedback screenshot is missing its download location.")
                        }
                        return .init(url: url, expirationDate: image.expirationDate, width: image.width, height: image.height)
                    }
                    return .init(id: entry.id, buildID: buildID, createdDate: attributes.createdDate,
                                 deviceModel: attributes.deviceModel, osVersion: attributes.osVersion,
                                 hasComment: attributes.comment.map { !$0.isEmpty },
                                 hasArtifact: artifacts.map { !$0.isEmpty },
                                 artifactCount: artifacts?.count ?? 0, artifacts: artifacts ?? [])
                }
                return (summaries, response.links.next, response.meta)
            }
            guard Set(entries.map(\.id)).count == entries.count else {
                throw ApogeeError.unexpectedAPIResponse("Feedback inventory contains duplicate IDs.")
            }
            return entries.sorted { $0.id < $1.id }
        }
    }

    public func crashLogText(feedbackID: String) async throws -> String? {
        do {
            return try await perform(operation: "crashLogText") {
                let output = try await client().betaFeedbackCrashSubmissions_crashLog_getToOneRelated(.init(
                    path: .init(id: feedbackID),
                    query: .init(fields_lbrack_betaCrashLogs_rbrack_: [.logText])
                ))
                let response = try output.ok.body.json
                guard !response.data.id.isEmpty else {
                    throw ApogeeError.unexpectedAPIResponse("Crash log identity is incomplete.")
                }
                guard let text = response.data.attributes?.logText, !text.isEmpty else {
                    return nil
                }
                return text
            }
        } catch ApogeeError.appStoreConnectHTTPError(_, let statusCode) where statusCode == 404 {
            // This to-one relationship reports an absent crash log as not found, and the
            // authorization middleware fails every non-2xx status before the generated client
            // can classify it. Only this status means a confirmed absence; an unauthorized,
            // rate-limited, or malformed response still fails the read.
            return nil
        }
    }

    public func app(id: String) async throws -> AppStoreConnectApp {
        try await perform(operation: "app") {
            let output = try await client().apps_getInstance(.init(
                path: .init(id: id),
                query: .init()
            ))
            return try mapApp(output.ok.body.json.data)
        }
    }

    public func apps(bundleID: String) async throws -> [AppStoreConnectApp] {
        try await perform(operation: "apps") {
            try await allPages { pageClient in
                let output = try await pageClient.apps_getCollection(.init(query: .init(
                    filter_lbrack_bundleId_rbrack_: [bundleID],
                    limit: 200
                )))
                let response = try output.ok.body.json
                return (response.data.map(mapApp), response.links.next, response.meta)
            }
        }
    }

    public func appStoreVersions(appID: String, version: String, platform: Platform) async throws -> [AppStoreConnectVersion] {
        try await perform(operation: "appStoreVersions") {
            try await allPages { pageClient in
                let output = try await pageClient.apps_appStoreVersions_getToManyRelated(.init(
                    path: .init(id: appID),
                    query: .init(
                        filter_lbrack_platform_rbrack_: [platform.appStoreVersionsQuery],
                        filter_lbrack_versionString_rbrack_: [version],
                        limit: 200
                    )
                ))
                let response = try output.ok.body.json
                return (response.data.map(mapVersion), response.links.next, response.meta)
            }
        }
    }

    public func updateVersionSettings(id: String, patch: VersionSettingsPatch) async throws -> AppStoreConnectVersion {
        try patch.validate()
        return try await perform(operation: "updateVersionSettings") {
            let releaseType = patch.releasePolicy.flatMap {
                Components.Schemas.AppStoreVersionUpdateRequest.dataPayload.attributesPayload.releaseTypePayload(rawValue: $0.releaseType)
            }
            let request = Components.Schemas.AppStoreVersionUpdateRequest(data: .init(
                attributes: .init(copyright: patch.copyright,
                                  earliestReleaseDate: patch.releasePolicy?.earliestReleaseDate,
                                  releaseType: releaseType),
                id: id, _type: .appStoreVersions
            ))
            let output = try await client().appStoreVersions_updateInstance(.init(path: .init(id: id), body: .json(request)))
            return try mapVersion(output.ok.body.json.data)
        }
    }

    public func createAppStoreVersion(appID: String, version: String, platform: Platform) async throws -> AppStoreConnectVersion {
        try await createAppStoreVersion(appID: appID, version: version, platform: platform, releasePolicy: .manual)
    }

    public func createAppStoreVersion(appID: String, version: String, platform: Platform, releasePolicy: VersionReleasePolicy) async throws -> AppStoreConnectVersion {
        try VersionSettingsPatch(releasePolicy: releasePolicy).validate()
        return try await perform(operation: "createAppStoreVersion") {
            let request = Components.Schemas.AppStoreVersionCreateRequest(data: .init(
                attributes: .init(earliestReleaseDate: releasePolicy.earliestReleaseDate, platform: platform.generated,
                                  releaseType: .init(rawValue: releasePolicy.releaseType), versionString: version),
                relationships: .init(app: .init(data: .init(id: appID, _type: .apps))),
                _type: .appStoreVersions
            ))
            let output = try await client().appStoreVersions_createInstance(.init(body: .json(request)))
            return try mapVersion(output.created.body.json.data)
        }
    }

    public func appStoreVersionLocalizations(versionID: String) async throws -> [AppStoreConnectLocalization] {
        try await perform(operation: "appStoreVersionLocalizations") {
            try await allPages { pageClient in
                let output = try await pageClient.appStoreVersions_appStoreVersionLocalizations_getToManyRelated(.init(
                    path: .init(id: versionID),
                    query: .init(limit: 200)
                ))
                let response = try output.ok.body.json
                return (response.data.map(mapLocalization), response.links.next, response.meta)
            }
        }
    }

    public func updateLocalization(id: String, patch: MetadataPatch) async throws -> AppStoreConnectLocalization {
        try MetadataURLValidation.validate(supportURL: patch.supportURL, marketingURL: patch.marketingURL)
        return try await perform(operation: "updateLocalization") {
            let request = Components.Schemas.AppStoreVersionLocalizationUpdateRequest(data: .init(
                attributes: .init(
                    description: patch.description,
                    keywords: patch.keywords,
                    marketingUrl: patch.marketingURL,
                    promotionalText: patch.promotionalText,
                    supportUrl: patch.supportURL,
                    whatsNew: patch.releaseNotes
                ),
                id: id,
                _type: .appStoreVersionLocalizations
            ))
            let output = try await client().appStoreVersionLocalizations_updateInstance(.init(
                path: .init(id: id),
                body: .json(request)
            ))
            return try mapLocalization(output.ok.body.json.data)
        }
    }

    public func builds(appID: String, buildVersion: String, appStoreVersion: String, platform: Platform) async throws -> [AppStoreConnectBuild] {
        try await perform(operation: "builds") {
            try await allPages { pageClient in
                let output = try await pageClient.builds_getCollection(.init(query: .init(
                    filter_lbrack_version_rbrack_: [buildVersion],
                    filter_lbrack_preReleaseVersion_period_version_rbrack_: [appStoreVersion],
                    filter_lbrack_preReleaseVersion_period_platform_rbrack_: [platform.buildsQuery],
                    filter_lbrack_app_rbrack_: [appID],
                    limit: 200
                )))
                let response = try output.ok.body.json
                return (response.data.map(mapBuild), response.links.next, response.meta)
            }
        }
    }

    public func build(versionID: String) async throws -> AppStoreConnectBuild? {
        try await perform(operation: "build") {
            let output = try await client(middlewares: [BuildLinkageMiddleware()]).appStoreVersions_getInstance(.init(
                path: .init(id: versionID),
                query: .init(fields_lbrack_appStoreVersions_rbrack_: [.build], include: [.build])
            ))
            let version = try output.ok.body.json.data
            guard version.id == versionID, let relationship = version.relationships?.build else {
                throw ApogeeError.unexpectedAPIResponse("The requested version or its build relationship was missing.")
            }
            guard let buildID = relationship.data?.id else {
                return nil
            }
            guard !buildID.isEmpty else {
                throw ApogeeError.unexpectedAPIResponse("The linked build ID was empty.")
            }
            let buildOutput = try await client().builds_getInstance(.init(path: .init(id: buildID)))
            let build = try buildOutput.ok.body.json.data
            guard build.id == buildID else {
                throw ApogeeError.unexpectedAPIResponse("The returned build did not match the relationship.")
            }
            return mapBuild(build)
        }
    }

    public func attachBuild(versionID: String, buildID: String) async throws {
        try await perform(operation: "attachBuild") {
            let request = Components.Schemas.AppStoreVersionBuildLinkageRequest(data: .init(
                id: buildID,
                _type: .builds
            ))
            let output = try await client().appStoreVersions_build_updateToOneRelationship(.init(
                path: .init(id: versionID),
                body: .json(request)
            ))
            _ = try output.noContent
        }
    }

    public func reviewSubmissions(appID: String, platform: Platform) async throws -> [AppStoreConnectReviewSubmission] {
        try await perform(operation: "reviewSubmissions") {
            try await allPages { pageClient in
                let output = try await pageClient.reviewSubmissions_getCollection(.init(query: .init(
                    filter_lbrack_platform_rbrack_: [platform.reviewSubmissionsQuery],
                    filter_lbrack_app_rbrack_: [appID],
                    limit: 200,
                    include: [.appStoreVersionForReview, .items],
                    limit_lbrack_items_rbrack_: 50
                )))
                let response = try output.ok.body.json
                return (response.data.map(mapReviewSubmission), response.links.next, response.meta)
            }
        }
    }

    public func createReviewSubmission(appID: String, platform: Platform) async throws -> AppStoreConnectReviewSubmission {
        try await perform(operation: "createReviewSubmission") {
            let request = Components.Schemas.ReviewSubmissionCreateRequest(data: .init(
                attributes: .init(platform: platform.generated),
                relationships: .init(app: .init(data: .init(id: appID, _type: .apps))),
                _type: .reviewSubmissions
            ))
            let output = try await client().reviewSubmissions_createInstance(.init(body: .json(request)))
            return try mapReviewSubmission(output.created.body.json.data)
        }
    }

    public func createReviewSubmissionItem(submissionID: String, versionID: String) async throws -> AppStoreConnectReviewSubmissionItem {
        try await perform(operation: "createReviewSubmissionItem") {
            let request = Components.Schemas.ReviewSubmissionItemCreateRequest(data: .init(
                relationships: .init(
                    appStoreVersion: .init(data: .init(id: versionID, _type: .appStoreVersions)),
                    reviewSubmission: .init(data: .init(id: submissionID, _type: .reviewSubmissions))
                ),
                _type: .reviewSubmissionItems
            ))
            let output = try await client().reviewSubmissionItems_createInstance(.init(body: .json(request)))
            return try .init(id: output.created.body.json.data.id)
        }
    }

    public func submitReviewSubmission(id: String) async throws -> AppStoreConnectReviewSubmission {
        try await perform(operation: "submitReviewSubmission") {
            let request = Components.Schemas.ReviewSubmissionUpdateRequest(data: .init(
                attributes: .init(submitted: true),
                id: id,
                _type: .reviewSubmissions
            ))
            let output = try await client().reviewSubmissions_updateInstance(.init(
                path: .init(id: id),
                body: .json(request)
            ))
            return try mapReviewSubmission(output.ok.body.json.data)
        }
    }

    public func reviewSubmission(id: String) async throws -> AppStoreConnectReviewSubmission {
        try await perform(operation: "reviewSubmission") {
            let output = try await client().reviewSubmissions_getInstance(.init(
                path: .init(id: id),
                query: .init(include: [.appStoreVersionForReview, .items], limit_lbrack_items_rbrack_: 50)
            ))
            return try mapReviewSubmission(output.ok.body.json.data)
        }
    }

    public func webhooks(appID: String) async throws -> [AppStoreConnectWebhook] {
        try await perform(operation: "webhooks") {
            try await allPages { pageClient in
                let output = try await pageClient.apps_webhooks_getToManyRelated(.init(
                    path: .init(id: appID),
                    query: .init(limit: 200)
                ))
                let response = try output.ok.body.json
                return (try response.data.map(mapObservableWebhook), response.links.next, response.meta)
            }
        }
    }

    public func createWebhook(appID: String, webhook: DesiredWebhook, secret: String) async throws -> AppStoreConnectWebhook {
        try await perform(operation: "create a webhook") {
            let request = Components.Schemas.WebhookCreateRequest(data: .init(
                attributes: .init(
                    enabled: webhook.enabled,
                    eventTypes: try webhook.eventTypes.map(generatedWebhookEventType),
                    name: webhook.name,
                    secret: secret,
                    url: webhook.url
                ),
                relationships: .init(app: .init(data: .init(id: appID, _type: .apps))),
                _type: .webhooks
            ))
            let output = try await client().webhooks_createInstance(.init(body: .json(request)))
            return mapWebhook(try output.created.body.json.data)
        }
    }

    public func updateWebhook(id: String, webhook: DesiredWebhook, secret: String?) async throws -> AppStoreConnectWebhook {
        try await perform(operation: "update a webhook") {
            let request = Components.Schemas.WebhookUpdateRequest(data: .init(
                attributes: .init(
                    enabled: webhook.enabled,
                    eventTypes: try webhook.eventTypes.map(generatedWebhookEventType),
                    name: webhook.name,
                    secret: secret,
                    url: webhook.url
                ),
                id: id,
                _type: .webhooks
            ))
            let output = try await client().webhooks_updateInstance(.init(
                path: .init(id: id),
                body: .json(request)
            ))
            return mapWebhook(try output.ok.body.json.data)
        }
    }

    public func deleteWebhook(id: String) async throws {
        try await perform(operation: "deleteWebhook") {
            let output = try await client().webhooks_deleteInstance(.init(path: .init(id: id)))
            _ = try output.noContent
        }
    }

    func allPages<Value>(
        incompleteInventory: any Error = ApogeeError.unexpectedAPIResponse("Collection pagination is incomplete or inconsistent."),
        _ load: (Client) async throws -> ([Value], String?, Components.Schemas.PagingInformation?)
    ) async throws -> [Value] {
        var values: [Value] = []
        var nextPageURL: String?
        var visitedLinks: Set<String> = []
        var expectedTotal: Int?

        for _ in 0..<100 {
            try Task.checkCancellation()
            let (page, next, meta) = try await load(client(nextPageURL: nextPageURL))
            if let total = meta?.paging.total {
                guard total >= 0, expectedTotal == nil || expectedTotal == total else {
                    throw incompleteInventory
                }
                expectedTotal = total
            }
            values.append(contentsOf: page)
            guard let next else {
                guard meta?.paging.nextCursor == nil, expectedTotal == nil || expectedTotal == values.count else {
                    throw incompleteInventory
                }
                return values
            }
            guard visitedLinks.insert(next).inserted else {
                throw ApogeeError.unexpectedAPIResponse("A collection repeated its next-page link.")
            }
            nextPageURL = next
        }

        throw ApogeeError.unexpectedAPIResponse("A collection exceeded the 100-page safety limit.")
    }

    func perform<Value>(operation: String, _ body: () async throws -> Value) async throws -> Value {
        do {
            return try await body()
        } catch let error as AppAvailabilityError {
            throw error
        } catch let error as SubscriptionSyncFailure {
            throw error
        } catch let error as SubscriptionStatusError {
            throw error
        } catch let error as ApogeeError {
            throw error
        } catch let error as ScreenshotError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ClientError {
            if let underlying = error.underlyingError as? AppAvailabilityError {
                throw underlying
            }
            if let underlying = error.underlyingError as? ApogeeError {
                throw underlying
            }
            if error.underlyingError is CancellationError || (error.underlyingError as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if error.underlyingError is AppStoreConnectTransportError || error.underlyingError is URLError {
                throw ApogeeError.appStoreConnectTransportFailed(operation: operation)
            }
            if let response = error.response {
                if error.underlyingError is AppStoreConnectDateDecodingError {
                    throw ApogeeError.appStoreConnectDateDecodingFailed(operation: operation, statusCode: response.status.code)
                }
                if error.underlyingError is DecodingError {
                    throw ApogeeError.appStoreConnectResponseDecodingFailed(operation: operation, statusCode: response.status.code)
                }
            }
            throw ApogeeError.appStoreConnectRequestFailed(operation: operation)
        } catch {
            throw ApogeeError.appStoreConnectRequestFailed(operation: operation)
        }
    }

    private func mapApp(_ app: Components.Schemas.App) -> AppStoreConnectApp {
        .init(id: app.id, bundleID: app.attributes?.bundleId, name: app.attributes?.name)
    }

    private func mapVersion(_ version: Components.Schemas.AppStoreVersion) -> AppStoreConnectVersion {
        .init(
            id: version.id,
            versionString: version.attributes?.versionString,
            state: version.attributes?.appVersionState?.rawValue,
            platform: version.attributes?.platform.flatMap(Platform.init(generated:)),
            releaseType: version.attributes?.releaseType?.rawValue,
            earliestReleaseDate: version.attributes?.earliestReleaseDate,
            copyright: version.attributes?.copyright
        )
    }

    private func mapLocalization(_ localization: Components.Schemas.AppStoreVersionLocalization) -> AppStoreConnectLocalization {
        let attributes = localization.attributes
        let locale = attributes?.locale ?? ""
        return .init(
            id: localization.id,
            locale: locale,
            metadata: .init(
                locale: locale,
                releaseNotes: attributes?.whatsNew,
                description: attributes?.description,
                keywords: attributes?.keywords,
                promotionalText: attributes?.promotionalText,
                supportURL: attributes?.supportUrl,
                marketingURL: attributes?.marketingUrl
            )
        )
    }

    private func mapBuild(_ build: Components.Schemas.Build) -> AppStoreConnectBuild {
        .init(
            id: build.id,
            version: build.attributes?.version,
            processingState: build.attributes?.processingState?.rawValue
        )
    }

    private func mapReviewSubmission(_ submission: Components.Schemas.ReviewSubmission) -> AppStoreConnectReviewSubmission {
        let items = submission.relationships?.items
        let itemIDs: [String]?
        if let data = items?.data,
           items?.meta?.paging.nextCursor == nil,
           items?.meta?.paging.total.map({ $0 == data.count }) ?? (data.count < 50) {
            itemIDs = data.map(\.id)
        } else {
            itemIDs = nil
        }
        return .init(
            id: submission.id,
            state: submission.attributes?.state?.rawValue,
            platform: submission.attributes?.platform.flatMap(Platform.init(generated:)),
            appStoreVersionID: submission.relationships?.appStoreVersionForReview?.data?.id,
            itemIDs: itemIDs
        )
    }

    private func mapObservableWebhook(_ webhook: Components.Schemas.Webhook) throws -> AppStoreConnectWebhook {
        guard !webhook.id.isEmpty, let attributes = webhook.attributes,
              attributes.name?.isEmpty == false, attributes.url?.isEmpty == false,
              attributes.eventTypes != nil, attributes.enabled != nil else {
            throw ApogeeError.unexpectedAPIResponse("Webhook response omitted its identity or observable settings.")
        }
        return mapWebhook(webhook)
    }

    // A successful mutation can return partial settings. Sync verifies them with a fresh list.
    private func mapWebhook(_ webhook: Components.Schemas.Webhook) -> AppStoreConnectWebhook {
        let attributes = webhook.attributes
        return .init(
            id: webhook.id,
            name: attributes?.name ?? "",
            url: attributes?.url ?? "",
            eventTypes: attributes?.eventTypes?.map(\.rawValue) ?? [],
            enabled: attributes?.enabled ?? false
        )
    }

    private func generatedWebhookEventType(_ rawValue: String) throws -> Components.Schemas.WebhookEventType {
        guard let eventType = Components.Schemas.WebhookEventType(rawValue: rawValue) else {
            throw ApogeeError.invalidWebhookEventType(rawValue)
        }

        return eventType
    }
}

// The generated optional maps both an omitted linkage and an explicit JSON null to nil.
// Only the latter confirms that the version has no attached build.
private struct BuildLinkageMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, body) = try await next(request, body, baseURL)
        guard let body else {
            return (response, nil)
        }
        let bytes = try await Data(collecting: body, upTo: .max)
        guard let document = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw ApogeeError.appStoreConnectResponseDecodingFailed(operation: "build", statusCode: response.status.code)
        }
        guard let version = document["data"] as? [String: Any],
              let relationships = version["relationships"] as? [String: Any],
              let build = relationships["build"] as? [String: Any], build["data"] != nil else {
            throw ApogeeError.unexpectedAPIResponse("The build relationship omitted its linkage data.")
        }
        return (response, HTTPBody(bytes))
    }
}

private struct AppStoreConnectTransportError: Error {}

private struct AppStoreConnectAuthorizationMiddleware: ClientMiddleware {
    var tokenProvider: AppStoreConnectTokenProvider
    let reportsAvailabilityErrors: Bool

    func intercept(
        _ request: HTTPRequest,
        body: HTTPBody?,
        baseURL: URL,
        operationID: String,
        next: @concurrent @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        var request = request
        request.headerFields[.authorization] = "Bearer \(try await tokenProvider.token())"
        let response: (HTTPResponse, HTTPBody?)
        do {
            response = try await next(request, body, baseURL)
        } catch let error as ClientError {
            if let underlying = error.underlyingError as? ApogeeError {
                throw underlying
            }
            if error.underlyingError is CancellationError || (error.underlyingError as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            // Classify at the transport boundary without retaining request data.
            throw AppStoreConnectTransportError()
        }
        guard (200..<300).contains(response.0.status.code) else {
            if reportsAvailabilityErrors {
                throw try await AppAvailabilityError.failure(status: response.0.status.code, body: response.1)
            }
            throw ApogeeError.appStoreConnectHTTPError(operation: operationID, statusCode: response.0.status.code)
        }
        return response
    }
}

extension Platform {
    fileprivate var generated: Components.Schemas.Platform {
        switch self {
        case .iOS:
            .IOS
        case .macOS:
            .MAC_OS
        case .tvOS:
            .TV_OS
        case .visionOS:
            .VISION_OS
        }
    }

    fileprivate var appStoreVersionsQuery: Operations.apps_appStoreVersions_getToManyRelated.Input.Query.filter_lbrack_platform_rbrack_PayloadPayload {
        switch self {
        case .iOS:
            .IOS
        case .macOS:
            .MAC_OS
        case .tvOS:
            .TV_OS
        case .visionOS:
            .VISION_OS
        }
    }

    fileprivate var buildsQuery: Operations.builds_getCollection.Input.Query.filter_lbrack_preReleaseVersion_period_platform_rbrack_PayloadPayload {
        switch self {
        case .iOS:
            .IOS
        case .macOS:
            .MAC_OS
        case .tvOS:
            .TV_OS
        case .visionOS:
            .VISION_OS
        }
    }

    fileprivate var reviewSubmissionsQuery: Operations.reviewSubmissions_getCollection.Input.Query.filter_lbrack_platform_rbrack_PayloadPayload {
        switch self {
        case .iOS:
            .IOS
        case .macOS:
            .MAC_OS
        case .tvOS:
            .TV_OS
        case .visionOS:
            .VISION_OS
        }
    }

    fileprivate init?(generated: Components.Schemas.Platform) {
        switch generated {
        case .IOS:
            self = .iOS
        case .MAC_OS:
            self = .macOS
        case .TV_OS:
            self = .tvOS
        case .VISION_OS:
            self = .visionOS
        }
    }
}
