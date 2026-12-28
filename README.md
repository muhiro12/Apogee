# Apogee

Apogee automates App Store releases on macOS through the official App Store
Connect API. Preview changes to localized metadata, screenshots and builds,
apply selected updates, and verify the result against App Store Connect.
Review submission is a separate operation.

- Use the `apogee` command line tool across multiple app repositories.
- Connect an [MCP client](docs/mcp.md) to the same executable over standard I/O.
- Pin `ApogeeCommandPlugin` through SwiftPM when a project needs a specific release.
- Use `ApogeeCore` to build custom release workflows in Swift.

The package uses Swift Package Manager and committed Swift client sources
generated from Apple's official App Store Connect API OpenAPI specification.

Apogee runs on macOS; an iOS app does not link it at runtime. See the
[adoption guide](docs/adoption.md) for introducing it alongside an existing
release process, and the [consumer example](Examples/ReleaseTools) for a runnable
library and command-plugin integration.

See the [public API contract](docs/public-api.md) for supported and provisional
surfaces, migration notes, and how to build the DocC reference. The generated
`AppStoreConnectGenerated` target is package-scoped implementation, not a consumer
product. Use `ApogeeCore` to access supported operations.

## Current Capability Status

The initial capability review is recorded in
[`docs/app-store-connect-capabilities.md`](docs/app-store-connect-capabilities.md).

Supported operations include:

- Read-only release status, including publication timing and review state
- Read-only localized metadata inspection and JSON snapshot export
- Read-only TestFlight crash and screenshot feedback summaries for candidate builds
- Optional feedback artifact export to explicit private storage without overwriting files
- Explicit App Store version creation with a manual default and optional release policy
- Offline metadata validation without API credentials
- Multiple-locale What's New updates
- Description, keywords, promotional text, support URL, and marketing URL updates
- Verified screenshot registration and replacement with private recovery originals
- Explicit copyright and version release-policy updates
- [Monthly subscription setup and regional price changes](docs/subscriptions.md)
- Build attachment
- Review submission with dry-run and read-back verification
- Webhook create/update sync with read-back verification, with destructive
  deletion gated separately

Partial or unsupported:

- Xcode Cloud workflow sync is visible in OpenAPI but intentionally unsupported
  until Apogee has a dedicated workflow config model.

## Installation and Invocation

### Shared CLI

For multiple apps on one Mac, install one executable and keep each app's
`apogee.json` and Store files in its own repository. Switching apps requires
no SwiftPM build. A shared update affects every workflow using that executable.

Use SwiftPM's experimental install command from a clean checkout of a
[published release](https://github.com/muhiro12/Apogee/releases). Replace
`<release-tag>` with the exact tag you intend to use.

```sh
tag='<release-tag>'
git clone --branch "$tag" --depth 1 https://github.com/muhiro12/Apogee.git
cd Apogee
git rev-parse HEAD
swift package experimental-install -c release --disable-automatic-resolution --product apogee
export PATH="$HOME/.swiftpm/bin:$PATH"
apogee --version
apogee --help
```

SwiftPM builds the current checkout with the committed dependency versions.
Record the tag and commit when installing. Add the PATH setting to your shell
configuration for future sessions, or use `$HOME/.swiftpm/bin/apogee` directly.
If your toolchain lacks `experimental-install`, use the
[SwiftPM command plugin](#swiftpm-command-plugin).

To change versions, prepare a clean checkout of the desired tag and check its
revision first. SwiftPM refuses to overwrite an installed executable. From the
new checkout, build before removing the old copy, then reinstall.

```sh
swift build -c release --disable-automatic-resolution --product apogee
swift package experimental-uninstall apogee
swift package experimental-install -c release --disable-automatic-resolution --product apogee
```

Run `command -v apogee` to check which executable your shell selects.
The standalone `apogee --version` and MCP initialization identify the same
build. A clean tagged checkout reports its release tag. Other builds report
`development`, with a revision and dirty marker when available. Source
archives without Git metadata cannot identify a tag.

From an app repository, inspect the local setup, then validate the inputs:

```sh
apogee doctor
apogee validate-metadata --output json
```

`doctor` reports configuration, credential availability, the selected app,
default platform and local metadata coverage. It can report missing items
and still exit successfully. Use `validate-metadata` to require valid files.
Add `doctor --check-remote` to resolve the selected app with a read-only API
request. This cannot establish write permissions.

For an existing release-tools package, keep its configuration in place:

```sh
apogee validate-metadata --apogee-config Tools/Release/apogee.json
```

For version-specific inputs, configure [version directories](#version-directories)
or pass `--metadata-path` with the directory containing the locale folders.
See [adoption](docs/adoption.md) for path resolution and a gradual switch
from the plugin.

### MCP server

After installing the shared CLI, configure a trusted MCP client to launch
`apogee mcp`. For example, register the executable with Codex using its full path.

```sh
codex mcp add apogee -- "$(command -v apogee)" mcp
```

Start with `validate-metadata` and an absolute metadata directory. No app
repository needs to be open. App Store Connect writes are disabled by default.
The client can still access local release files and request exports. See
[MCP setup and permissions](docs/mcp.md) before configuring credentials or writes.

### SwiftPM Command Plugin

For independent project pins or CI, add Apogee to a dedicated macOS
release-tools package and commit its `Package.resolved`.

```swift
dependencies: [
    .package(url: "https://github.com/muhiro12/Apogee.git", exact: "<release-tag>"),
]
```

Replace `<release-tag>` with the GitHub Release tag your repository should pin,
after that tag is published. Use the local consumer example before publication;
a version mentioned in documentation is not evidence that a tag exists.

Run Apogee through the command plugin from that package:

```sh
swift package plugin --allow-network-connections all apogee update-release-notes \
  --version 1.2.3 \
  --dry-run
```

SwiftPM command plugins are sandboxed. Apogee talks to App Store Connect, so
plugin invocations must allow network access explicitly with
`--allow-network-connections all`.

For Apogee's top-level help, pass SwiftPM's argument separator before `--help`:

```sh
swift package plugin --allow-network-connections all apogee -- --help
```

### Local development

Run `swift run apogee --help` from an Apogee checkout to try the current
sources without installing the CLI.

## Authentication

Apogee keeps repository-safe defaults in a root `apogee.json` file and reads
App Store Connect API key material from environment variables by default.
The current authentication flow requires a **team API key** and its issuer ID;
individual API keys are not supported. See Apple's
[API key setup](https://developer.apple.com/help/app-store-connect/get-started/app-store-connect-api/).

Minimal `apogee.json`:

```json
{
  "bundleID": "com.example.app"
}
```

Commit this file when it contains only non-secret identifiers and paths. When
paths are omitted, Apogee uses these repository layout defaults:

```json
{
  "metadataPath": "AppStore/Metadata",
  "screenshotsPath": "AppStore/Screenshots",
  "webhooksPath": "AppStore/webhooks.json"
}
```

`defaultPlatform` is optional and defaults to `IOS`. CLI options such as
`--app-id`, `--bundle-id`, `--metadata-path`, `--screenshots-path`, `--config`,
and `--platform` override values from the configuration file. Use
`--apogee-config` to point at a different JSON file.

Relative configured paths and omitted layout defaults resolve beside the loaded
JSON file. Explicit CLI path overrides resolve from the working directory. The
plugin uses the consumer package directory as its working directory.

For local use, point Apogee at a private key file outside the repository:

```sh
export ASC_KEY_ID="YOUR_KEY_ID"
export ASC_ISSUER_ID="YOUR_ISSUER_ID"
export ASC_PRIVATE_KEY_PATH="/path/to/AuthKey_YOUR_KEY_ID.p8"
```

For CI, store the private key PEM as a secret and expose it as base64 text:

```sh
export ASC_KEY_ID="YOUR_KEY_ID"
export ASC_ISSUER_ID="YOUR_ISSUER_ID"
export ASC_PRIVATE_KEY_BASE64="BASE64_ENCODED_P8_CONTENTS"
```

`ASC_PRIVATE_KEY_BASE64` takes priority over `ASC_PRIVATE_KEY_PATH` when both
are present. Private keys are never stored in the repository. JWTs are signed
with ES256 and sent as bearer tokens to App Store Connect.

Plans and command output must not include private key material, JWT bearer
tokens, or webhook secret values. Webhook plans may include the secret
environment variable name so dry-runs remain reviewable without exposing the
secret itself.

### Private credential file

To share a team key across CLI and MCP sessions without a shell wrapper,
create a private JSON file outside the repository. For example, use
`$HOME/.config/apogee/credentials.json` with the following fields:

```json
{
  "keyID": "YOUR_KEY_ID",
  "issuerID": "YOUR_ISSUER_ID",
  "privateKeyPath": "/absolute/path/to/your-key.p8"
}
```

Keep both files owned by the current user, with permissions `0600` or
`0400`. Use regular files up to 64 KiB each, no symbolic links, and a private
parent directory.
The key path must be absolute. Pass the JSON path explicitly:

```sh
apogee doctor --credentials-file "$HOME/.config/apogee/credentials.json"
apogee mcp --credentials-file "$HOME/.config/apogee/credentials.json"
```

This selects one complete account for the command or server. Restart the
server after changing the JSON or its referenced key. Missing or
invalid files never fall back to environment credentials. No file is
auto-discovered. Keep credentials out of `apogee.json` and tool arguments.

## Metadata Layout

### Version directories

Use an optional `{version}` placeholder in configured input paths:

```json
{
  "bundleID": "com.example.app",
  "metadataPath": "AppStore/Metadata/{version}",
  "screenshotsPath": "AppStore/Screenshots/{version}"
}
```

```sh
apogee doctor --version 2.0
apogee validate-metadata --version 2.0
apogee update-metadata --version 2.0 --dry-run
```

The version must consist of digits separated by optional dots, such as
`2.0` or `2.0.1`. Apogee never picks the latest folder. Explicit path
arguments override configuration and are used literally.

### Default layout

```text
AppStore/Metadata/
  ja/release_notes.txt
  ja/description.txt
  ja/keywords.txt
  ja/promotional_text.txt
  ja/support_url.txt
  ja/marketing_url.txt
  en-US/release_notes.txt
  en-US/description.txt
  en-US/keywords.txt
  en-US/promotional_text.txt
  en-US/support_url.txt
  en-US/marketing_url.txt
```

Locales must already exist in App Store Connect. Apogee reports a missing
locale as an error instead of creating one automatically.
See [localized URL fields](docs/metadata-urls.md) for validation and empty-file behavior.

See [version settings](docs/version-settings.md) for copyright and manual, automatic,
or scheduled publication policy, independently of localized metadata.

## Screenshot Layout

```text
AppStore/Screenshots/
  ja/IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY/01.png
  ja/IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY/02.png
  en-US/IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY/01.png
  en-US/IPHONE_DYNAMIC_ISLAND_LARGE_DISPLAY/02.png
```

`update-screenshots` defaults to dry-run. Apply supports new registration and
replacement through Apple's App Asset Library. It verifies replacement assets
before removing obsolete placements and retains shared images for recovery. Add `--progress` for stage
observations on stderr while keeping final JSON on stdout. See
[screenshot updates](docs/screenshots.md) for display classes including iPhone Duo, migration from
legacy directories, confirmation, recovery, and interrupted-upload handling.

## App distribution

Run `apogee app-availability --output json` with a configured app or an
explicit `--app-id` or `--bundle-id`. The MCP tool uses the same name.
This reads configured territories, including the setting for new territories
when present. Actual storefront publication and subscription availability
are separate checks. A verified empty set has zero returned territories.
An inaccessible or missing resource (including HTTP 404) leaves coverage
unverified and fails the call. No distribution settings are changed.

## Subscription status

Use [monthly subscription setup](docs/subscriptions.md) to create a group
and product, configure localized values and sales territories, or schedule
price changes. Preview `create-subscription` and `sync-subscription` separately.
A changing apply requires the matching dry-run token.

Run `apogee subscription-status --product-id example.monthly --output json`
with a configured app or an explicit `--app-id` or `--bundle-id`. The MCP
tool is `subscription-status` with `product_id` and the same app selection.
The lookup requires one exact match across all subscription groups.
JSON includes localized values, available territories and all price records
returned by Apple, including any scheduled prices. If the response contains
volume pricing tiers, the report fails because a single base price would
omit those tiers. Keep this output private.

The subscription period and each price's payment plan are separate.
For example, an ordinary monthly subscription can have a `ONE_MONTH`
period and `UPFRONT` payment. Apple uses `MONTHLY` for monthly installments
on a 12-month commitment. See
[Apple's subscription pricing guide](https://developer.apple.com/documentation/appstoreconnectapi/configuring-subscription-prices-across-territories).
The report neither changes prices nor predicts future currency adjustments.
Product state alone cannot establish review readiness or purchase and restore behavior.

## CLI Examples

The examples below use the direct `apogee` executable. When using the SwiftPM
command plugin, replace the leading `apogee` with
`swift package plugin --allow-network-connections all apogee`.

```sh
apogee validate-metadata --release-notes-only

apogee release-status --version 1.2.3
apogee release-status --version 1.2.3 --all-platforms

apogee build-feedback --version 1.2.3 --build-version 123 --output json

apogee create-version --version 2.0 --dry-run

apogee read-metadata --version 1.2.3 --save-to /private/path/metadata-snapshot.json

apogee update-release-notes \
  --version 1.2.3 \
  --dry-run

apogee update-metadata \
  --version 1.2.3 \
  --dry-run

apogee attach-build \
  --version 1.2.3 \
  --build-version 123 \
  --dry-run

apogee update-screenshots \
  --version 1.2.3 \
  --dry-run

apogee submit-for-review \
  --version 1.2.3 \
  --dry-run

apogee sync-webhooks \
  --dry-run
```

These examples assume root `apogee.json` provides the app lookup. The
`AppStore/Metadata`, `AppStore/Screenshots`, and `AppStore/webhooks.json` paths
are used by default unless overridden. Use `--app-id` when you already know the
App Store Connect app id. If both `--app-id` and `--bundle-id` are provided,
`--app-id` wins.

## Dry Run and Apply

Status and plan commands accept `--output json` for versioned, machine-readable
successful results. Text remains the default. See [JSON output](docs/json-output.md)
for target identity, verification scope, and failure handling.

`create-version` creates only the version resource and defaults to manual release.
Use `--release-type AFTER_APPROVAL`, or `SCHEDULED` with `--earliest-release-date`,
to choose an explicit automatic policy. It refuses existing versions and verifies
the new version after apply.
See [version creation](docs/version-creation.md) for permissions and recovery.

Dry-run mode is the default. A dry run still authenticates to App Store Connect,
reads the current remote state, compares it with repository files or command
inputs, and prints the plan that `--apply` would attempt. It does not create,
update, submit, or delete resources.

`--apply` is required before Apogee mutates App Store Connect. Apply operations
perform read-back verification when the operation supports a safe verification
path.

For destructive operations, Apogee also requires a plan token from a prior
dry-run and `--allow-destructive`. The token is derived from the exact plan
title and action values, including current and desired values, so a changed plan
requires a fresh dry-run token. This prevents accidental deletion from a single
command invocation.

Preserve dry-run defaults, explicit apply, destructive plan confirmation, and
fail-closed handling of unknown or incomplete remote state. Keep credentials,
private keys, webhook secrets, real account payloads, and unpublished adopter
metadata out of source control and test fixtures.

See [candidate build feedback](docs/build-feedback.md) for privacy and interpretation
boundaries when inspecting TestFlight evidence before attachment or submission.

## Versioning and Stability

Apogee follows semantic versioning, with release tags and titles in
`major.minor.patch` format without a `v` prefix. The compatibility contract covers
its documented package products, CLI commands and options, configuration keys,
default repository layout, and release-safety behavior. New commands, options,
configuration keys, and supported App Store Connect operations can be added in
minor releases when they are backward-compatible. Patch releases contain
backward-compatible bug fixes. Renaming or removing existing
public surfaces, changing documented defaults, or weakening the dry-run/apply
safety model requires a new major version.

The Git tag and GitHub Release are the package version source of truth. Avoid
adding a separate checked-in source version string or README "current version"
value that release automation must keep in sync with tags.

Version 1.5.0 includes an explicit compatibility exception for the
[Asset Library migration](docs/public-api.md#asset-library-migration). Existing
screenshot users must review its input, recovery, verification, and error-handling
changes before updating.

The [Release workflow](.github/workflows/release.yml) verifies `main` with the
same checks as pull requests before publishing. A normal push to `main` increments
the minor version and resets the patch to zero, such as `1.0.1` to `1.1.0`.
To select a major or patch
version for a push, add a `Release-Version: 2.0.0` or `Release-Version: 1.1.1`
trailer to that push's final commit message. Select the major version before
merging a breaking change to `main`. An explicit version supplied through
**Actions → Release → Run workflow** on `main` takes
precedence over the trailer. Major and patch releases require one of these explicit
version selections; ordinary pushes never select them automatically.
Rerunning a completed release reuses its tag. Releases contain source archives;
the workflow does not upload compiled binaries or contact App Store Connect.

For documentation or release-automation maintenance that should not publish a
package, use a `Release-Version: none` commit trailer or dispatch with version
`none`. All CI checks still run, but no tag or release is created or changed.

Apogee's minimum Swift tools version tracks the Swift version bundled with the
first official release of the Xcode major series that Apogee supports. The
initial public baseline is Xcode 26.0 / Swift tools 6.2. Later Xcode point
releases can build the package, but the public SwiftPM manifests should not move
to a later tools version unless Apogee intentionally raises its supported Xcode
major baseline.

The safety contract is intentionally more stable than any individual
capability: dry-run remains the default, `--apply` is required for every App
Store Connect mutation, destructive operations require a prior plan token plus
`--allow-destructive`, and operations without a safe verification path must fail
closed or remain unsupported.

## Licensing and Third-Party Software

Apogee does not grant a license for its original source code. Public visibility
does not grant general permission to reuse or redistribute that code.
Third-party components retain their own licenses; see the
[dependency license inventory](docs/third-party-software.md).

## Maintainer OpenAPI Update

Apogee does not redistribute Apple's App Store Connect OpenAPI document.
Maintainers download it from Apple and update the committed generated Swift
client sources with:

```sh
swift run --package-path Tools/OpenAPIGeneration update-app-store-connect-client
```

The maintainer tool writes temporary OpenAPI files under `.build/` and copies
only the generated Swift sources into `Sources/AppStoreConnectGenerated/GeneratedSources/`.
Do not hand-edit generated Swift or commit Apple's downloaded OpenAPI document.
See [`docs/openapi-generation.md`](docs/openapi-generation.md) for the current
generation baseline.

## Development and Verification

`ApogeeCore` owns planning, validation, and verified execution; `apogee` and
`ApogeeCommandPlugin` adapt it to command-line use. Apogee is a macOS
release-operations package, not an iOS runtime dependency. Keep app-specific
behavior and private release plans in adopting repositories.

Use the standalone SwiftPM verification path from the repository root:

```sh
swift test
swift test --package-path Tools/OpenAPIGeneration
swift build -c release --product apogee
bash Tests/Integration/cli-smoke.sh .build/release/apogee
```

For public library, CLI, or plugin changes, also run the two commands in the
[separate consumer example](Examples/ReleaseTools/README.md). Preserve the
supported Swift tools baseline in every package manifest. Tests and smoke
checks must not require real App Store Connect credentials or make remote
mutations. Use `git diff --check` before committing.

Use the actual release Xcode for compatibility evidence, record Xcode and Swift
versions, and keep newer-beta results separate. SwiftPM is the standalone
package and CI path. If an active Xcode workspace is used, discover its available
actions, record its original scheme and destination, and restore them after
verification.

Build/test success does not establish live API write permissions, App Review
acceptance, or publication; keep these adopter checks separate in the
[adoption guide](docs/adoption.md#verification-before-a-package-release).
CI and dependency alert ownership are documented in
[dependency maintenance](docs/dependency-maintenance.md).
