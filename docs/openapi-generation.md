# OpenAPI Generation

Apogee uses Swift source generated from Apple's App Store Connect API OpenAPI
specification, but the Apple OpenAPI document itself is not redistributed in
this repository.

Maintainers update the generated client by running:

```sh
swift run --package-path Tools/OpenAPIGeneration update-app-store-connect-client
```

The updater is a separate maintainer-only Swift package under
`Tools/OpenAPIGeneration`. The root Apogee package does not depend on Swift
OpenAPI Generator during normal package resolution or builds.

The maintainer package follows Apogee's public Swift tools baseline unless the
generator itself requires a newer version. If that happens, the higher
requirement should stay isolated to maintainer-only tooling.

The tool downloads the current Apple OpenAPI zip, trims it to the operations
Apogee uses, creates a temporary Swift package under `.build/`, resolves and
runs Swift OpenAPI Generator from that temporary package, and copies only the
generated Swift sources into `Sources/AppStoreConnectGenerated/GeneratedSources/`.

Newer generators split types into namespace files (`Types+*.swift`). The updater
installs every client/type fragment, clears temporary output before generation,
and removes obsolete installed fragments when switching generator versions.
Apple's specification and other generator inputs are never copied into the target.

Generated declarations use `accessModifier: package`: only targets in Apogee can
use them. The supported consumer boundary is `ApogeeCore`. Change generation
configuration and rerun this tool instead of editing generated Swift directly.
For a reproducible configuration-only update, use `--spec-url file:///.../spec.zip`
with a locally retained baseline archive. Keep the archive and extracted JSON
outside source control, and compare the reported SHA-256 before accepting output.

The updater fails closed when the archive or extracted specification exceeds its
resource limits. Downloads and individual JSON documents are limited to 64 MiB,
archive listings to 1 MiB, candidate JSON entries to 16, and JSON traversal to
128 nested levels. These limits are intentionally above the current Apple
specification while preventing an alternate or compromised archive from
consuming unbounded maintainer or CI resources.

The trim step keeps only the operations called by the production adapter and
their transitive referenced schemas. Unused resource endpoints are not generated
speculatively; add an operation when its
adapter implementation and verification require it.
`appStoreVersions_createInstance` supports explicit version creation with manual,
automatic, or scheduled release; the adapter sends only platform, version, release
policy, and a scheduled date when selected, without metadata or build relationships.
`appStoreVersions_updateInstance` supports explicit version settings; only copyright,
release type, and a scheduled date are sent, never build relationships or other
attributes.

The app distribution reader selects only the app's `appAvailabilityV2`
relationship and its paginated `territoryAvailabilities` collection. It
requests territory linkage and the explicit availability flag, independently
of release status or subscription availability.

The subscription reader uses seven GET operations. It follows the app's
groups, filtered subscriptions, group and product localizations, subscription
availability, available territories and prices. Price requests include
territories and subscription price points. The setup and pricing workflows add creation, localization,
plan availability, price point and equalization operations. The 4.6.1
price change preview checks the subscriber impact before a dated price
write. No subscription or schedule deletion operation is generated.

The two app-scoped beta feedback collection operations support read-only
candidate-build inspection; feedback deletion is not generated. Screenshot feedback
carries its image locations in those collection responses, so exporting screenshots
needs no further operation. `betaFeedbackCrashSubmissions_crashLog_getToOneRelated`
reads one crash log's text for the explicit export destination; the linkage-only
relationship read is not generated because that related read already reports a
confirmed absence.

Screenshot operations cover only standard version localizations, individual assets,
and ordering. Binary upload requests use the returned operations through a separate
credential-free transport; they are not App Store Connect API calls.

The trim step removes OpenAPI
`deprecated` markers from the generator input. Swift OpenAPI Generator currently
turns those markers into Swift deprecation annotations that are then referenced
inside generated initializers, producing noisy build warnings for package users.

The generated Swift sources are committed so package users do not need to fetch
Apple's OpenAPI document or run the generator during normal `swift build`.

Current generation baseline:

- Source URL: `https://developer.apple.com/sample-code/app-store-connect/app-store-connect-openapi-specification.zip`
- Download checked: `2026-12-28`
- App Store Connect API version in spec: `4.6.1`
- Swift OpenAPI Generator version: `1.12.2`
- Specification SHA-256: `ba2ab338aa3ecb68948aefa5514d56d22df933422b9d8b5b25f17569e0d3e259`

The package requires Swift OpenAPI Runtime 1.13.0 or later and is verified with
1.13.4. Generator 1.12.2 remains pinned for the supported Swift 6.2/6.3 toolchains:
1.14.4 emits unused access-level imports in generated namespace files, causing
the [warnings-as-errors builds](https://github.com/muhiro12/Apogee/actions/runs/42818525225)
to fail on Xcode 26.0.1 and 26.6. Its generated
diagnostic annotations only apply to Swift 6.4 and later. Reconsider the pin when
upstream output passes both supported CI toolchains; do not patch generated Swift
or disable the warning gate. The API 4.6.1 specification remains the source for
Apogee's selected operations.

Asset Library operations include reference data, the app's library, image
reservation/read/commit, scoped localization placements, placement creation and
removal, and ordering. Image deletion is deliberately absent because images can
be shared across surfaces. Legacy screenshot operations remain generated only
for Apogee's existing low-level public API; production automation uses the new
operations and never falls back to the legacy endpoints.

The trimmer distributes common object properties into
`anyOf` request alternatives so required-only constraints keep their fields.
It also decodes placement relationships by their required image/video key:
the source schema's nested `mediaType` discriminator refers to an attribute
outside the relationships object. The adapter separately validates media type
and parent scope. Regression coverage checks normalized constraints and actual
request/response encoding; generated Swift is never patched by hand.

The trimmer preserves `AppAssetLibraryPlacementState` as a string rather than a
closed generated enum. The public backend was observed returning `ACTIVE`, which
is absent from both the 4.5.1 and 4.6 specifications. Keeping raw values lets the
workflow accept the established ready states and report unsupported states
explicitly before placement changes. This normalization applies only to placement
state; other generated enums and identity/scope validation remain unchanged.
See [placement lifecycle](screenshots.md#placement-lifecycle) for the acceptance
boundary and remaining live-verification limits.

## API 4.6 update

[API 4.6](https://developer.apple.com/documentation/appstoreconnectapi/app-store-connect-api-4-6-release-notes)
adds subscription retention messaging and deprecates the `INSTALLS` sales report
type. Apogee uses neither operation family. Its selected operations are unchanged;
the regenerated shared models include the new retention-message relationships and
related response types. This does not add retention-message automation to Apogee.

Screenshot placement creation still sends only the image and standard version
localization relationships. The existing schema normalizations remain in place:
4.6 still omits `ACTIVE` from placement states and retains the nested discriminator
and composed request shapes described above. Adapter tests verify request encoding,
scoped read-back, and rejection of placements belonging to other parent resources.
