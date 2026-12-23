# Adopting Apogee for release operations

Apogee runs on macOS alongside the tools that prepare and distribute an app.
The iOS app, extensions, widgets and watch app do not need to link
`ApogeeCore`. Choose a [shared CLI](../README.md#shared-cli) for a single
installation across apps, or a dedicated macOS SwiftPM package for independent
project pins and CI.

## Install a tag with Mint

If you want to select a GitHub release tag without managing a checkout,
[Mint](https://github.com/yonaskolb/Mint) can build and cache the Swift
package. This is an optional alternative to SwiftPM's experimental install
command. Replace `<release-tag>` with the tag you want to use.

```sh
brew install mint
tag='<release-tag>'
mint install "muhiro12/Apogee@$tag"
export PATH="$HOME/.mint/bin:$PATH"
mint list
command -v apogee
```

The first install of a tag builds from source. Run `mint install` with
another tag to switch the shared executable. To use a specific version
without changing the shared link, run it through Mint from the app repository:

```sh
mint run "muhiro12/Apogee@$tag" apogee validate-metadata
```

Check which executable your shell selects if both Mint and SwiftPM have
installed Apogee. A project that requires its own committed dependency
resolution can keep using the SwiftPM plugin.

## Try the shared CLI alongside the plugin

Keep your existing package and run both commands from the app repository.
Run the CLI from the same directory as the plugin to preserve relative CLI
overrides. Use the same absolute input directory for version-specific files.

```sh
swift package --package-path Tools/Release plugin \
  --allow-network-connections all apogee validate-metadata
(cd Tools/Release && apogee validate-metadata)
```

Compare the locales, then check the app identity, platform and version with
`release-status` before planning a write. Keep the existing invocation available
until you have verified the new path. The shared CLI runs with your shell's
permissions. The SwiftPM command plugin runs in its plugin sandbox.

## Stage adoption around a release

Start read-only adoption while the current version is in review or awaiting
publication. `release-status` does not change that version. Keep developing the
app while waiting for an editable version on which to verify writes.

| Current release stage | Adoption work to complete now | Work to complete later |
| --- | --- | --- |
| In review or awaiting publication | Select a release, configure authentication, validate local metadata, and compare read-only status with App Store Connect. | Verify writes against the actual next version when it exists and is editable. |
| The next version can be created and the target version is editable | Dry-run approved metadata, apply the changes, and verify read-back. | Finalize metadata, attach the build, and submit for review when the app release is ready. |

Apple requires the current version to be **Ready for Distribution** before
creating the next version; follow its
[new-version procedure](https://developer.apple.com/help/app-store-connect/update-your-app/create-a-new-version/).
Confirm that the target fields are editable before testing writes. Read-only
success proves neither write access nor field editability. Adoption does not
require withdrawing a review or creating a dummy version.

1. Keep the existing release process available while introducing Apogee. A
   version already in review or awaiting publication need not be resubmitted for
   adoption. Use `release-status` to observe it.
2. For a shared CLI, record the selected tag and check `command -v apogee`
   before use. For the plugin, pin a published tag in a macOS SwiftPM
   package and commit the consumer's
   `Package.resolved`. Test tool updates separately from the final app candidate.
   The [consumer example](../Examples/ReleaseTools) uses a local checkout to
   verify integration before a tag is published.
3. Start with `validate-metadata`, then a remote dry run of `update-release-notes`
   against an existing editable version. Review every locale and the full text.
   Only present files for selected fields are updated; omitted fields and locales
   are left alone. Empty files intentionally clear fields if Apple permits it.
   An empty directory or no matching files is an error.
4. After validating real-account API access and read-back, adopt metadata updates
   and build attachment. Keep review submission a separate explicit operation
   until the entire app release is ready.
5. Expand use for a subsequent major app update after those steps work. New
   screenshots, review details, privacy declarations, subscriptions, or a release
   date decision may still require App Store Connect or other Apple tools.

The sample manifest does not imply a published release tag. Confirm permission
to use Apogee, package publication, and the adopter's selected version before
distributing a pinned dependency to other repositories.

## Commands and paths

Remote commands currently require a team API key, key ID, issuer ID, and private
key. Configure credentials as described in the [README](../README.md#authentication).
Keep the private key outside the repository. Team keys have account-wide app
access; a configured app ID selects Apogee's target but does not restrict the
key's permissions. Individual API keys are not supported by the current signer.

Run these examples beside `apogee.json`. For the plugin, replace the leading
`apogee` with `swift package plugin --allow-network-connections all apogee`
from the adopting release-tools package directory:

```sh
CURRENT_VERSION=1.2.3
apogee validate-metadata --release-notes-only
apogee release-status --version "$CURRENT_VERSION"
```

When the actual next version does not exist, use the explicit
[`create-version` operation](version-creation.md): plan first, then apply to
create it for manual release. This is separate from metadata and submission.

Once the actual next version exists and its metadata is editable:

```sh
NEXT_VERSION=1.3.0
apogee update-release-notes \
  --version "$NEXT_VERSION" --dry-run
```

After metadata verification, when the app build is ready:

```sh
apogee attach-build \
  --version "$NEXT_VERSION" --build-version 124 --dry-run
apogee submit-for-review \
  --version "$NEXT_VERSION" --dry-run
```

The plugin runs in the consumer package directory. Relative paths inside
`apogee.json`, including omitted layout defaults, resolve beside that JSON file.
Explicit CLI path overrides resolve from the working directory. Thus an absolute
`--apogee-config` path also works outside the configuration directory.

`validate-metadata` checks selected local UTF-8 files, path safety, and that
matching metadata exists. It does not check Apple's locale availability,
character limits, editability, or account permissions. It needs no API credentials
and makes no network requests; SwiftPM may still fetch dependencies. Remote dry
runs authenticate and read App Store Connect.

The default API transport uses an ephemeral session with response caching
disabled, so plans and read-back fetch current state without a disk cache.
No cache-directory setup is needed for the command plugin. Library consumers
can still inject their own transport.

Replace `--dry-run` with `--apply` only for the operation being approved. They
are mutually exclusive. After an approved metadata apply, verify every selected
locale and field against the intended input, then run a fresh metadata dry run
to confirm no differences remain. For an independent check, inspect App Store
Connect or read the target through a separate App Store Connect API client.
Record which method was used; an API comparison does not establish UI behavior.
`release-status` has no apply mode and does not display metadata text.
Use [`--output json`](json-output.md) for status and plan results in scripts.
Always check the exit status; failed or partially applied operations emit no
successful JSON document.
Use `read-metadata` for complete stored values, without preparing local inputs.
See [metadata snapshots](metadata-snapshots.md) for the JSON format and safe export.

### Verify writes before final release text is ready

With explicit approval of the target version, fields, locales, and full text,
temporary metadata can be used on the actual editable next version. Keep a
private record of the original values and review the entire dry-run plan before
applying. Verify read-back and a fresh zero-diff dry run using the same input;
also compare unrelated fields with their original values when checking that
the update was scoped correctly.

Record that the text is temporary, whether it remains on the version, and when
it will be replaced or restored. An apply does not restore the original values
automatically. Replace temporary text with approved final metadata and verify
it before submitting the app for review. This validates the metadata workflow
without requiring the final release text to be ready or authorizing submission.

## Coordinate review and publication

`release-status` shows the version's App Store state, release type, earliest
release date in UTC, attached build, and matching review submissions. A review
submission in `COMPLETE` is not proof that the app is published. Check the version
state and the public storefront separately.

Submission plans also show release type and earliest release date:

| Release type | Timing responsibility |
| --- | --- |
| `MANUAL` | Release the approved version explicitly in App Store Connect. |
| `AFTER_APPROVAL` | Apple may publish the version after approval. |
| `SCHEDULED` | Apple applies the configured earliest release date after approval. |
| Unknown | Confirm the release setting in App Store Connect before applying. |

Set or change publication timing in App Store Connect before submission. Apogee
does not choose release dates, change release type, start phased release, or
publish an approved version. See Apple's
[release options](https://developer.apple.com/help/app-store-connect/manage-your-apps-availability/select-an-app-store-version-release-option/).

## Failure and recovery

- Metadata writes are sequential and not transactional. If a locale fails, earlier
  updates may already exist. Fix the cause, run a fresh dry run, and apply remaining
  differences. An error does not roll back earlier writes.
- Build selection uses the exact app, platform, marketing version, and build
  number. Processing state must be `VALID`. This does not prove export-compliance
  completion or App Review eligibility.
- Review submission checks the attached build and item linkage before submitting.
  It reuses a matching prepared submission or one unambiguous empty draft,
  including a draft left by a failed item-creation request. It rejects unknown,
  truncated, or extra items. Manage submissions that deliberately bundle other
  content in App Store Connect.
- If a review write times out, inspect `release-status` and run a fresh dry run.
  The request may have succeeded remotely. Apogee does not automatically retry
  writes or resubmit matching versions that are already submitted.
- Webhook sync validates event names and loads all required create/rotation secrets
  before writes. Deletions also require `--allow-destructive` and the exact token
  from a fresh dry run. Secret rotation is not observable in read-back; remove
  `rotateSecret` after a successful intentional rotation.
- HTTP errors preserve status and operation without response bodies or credentials.
  Resolve authentication, permission, resource-state, or rate-limit issues before
  retrying. Repeated, unsafe, or over-100-page collections fail closed.
- Transport failures and response-decoding failures have separate messages.
  Decoding errors identify the operation and observed HTTP status; invalid dates
  are identified when the date decoder detects them. A successful HTTP status
  with a decoding error does not establish valid release state. Error messages
  omit response content, request metadata, and authentication details.

Keep one writer per app/version or webhook configuration during apply. A dry run
does not lock remote resources, and these operations have no shared transaction.
Metadata plans contain full current and desired values. Keep real plan output and
unpublished adopter evidence in private storage.

## Version-level settings

Use [version settings](version-settings.md) to inspect and explicitly change
copyright or publication policy before submission. Creation retains its manual
release default; changing settings does not create or submit a version.

## Capability boundaries

Metadata and submission operations require an existing target version. The explicit
`create-version` command can create it for manual release; it does not create an
app record. Apogee does not archive or upload binaries, create locales, configure
pricing or subscriptions, or edit review/privacy declarations. Required locales
and uploaded builds must be available for the subsequent operations.
Screenshot registration and replacement use a separate [verified recovery workflow](screenshots.md).
Xcode Cloud workflow sync remains unsupported. Neither is a prerequisite for
release-note and metadata adoption.

## Verification before a package release

Run [the repository checks](../README.md#development-and-verification) and the
consumer example on the supported
shipping Xcode. CI covers the first supported Swift tools series and the selected
Xcode 26 point release. Keep newer-Xcode results separate; a beta-only success
does not clear the shipping baseline. Runner availability is defined by the
[official image inventory](https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md).

Tests prove simulated API behavior and local consumer execution. They do not
establish real-account permissions, successful App Store Connect mutations,
App Review acceptance, storefront publication, or the adopting app's quality.
Those checks belong to the actual adopter and its intended release.

### Verify a published release

Before adopting a published package version:

- Confirm that the Release workflow publishes the intended commit, automatically
  increments a subsequent version, and reuses the same tag when rerun.
- Resolve an exact published tag from a separate macOS package and exercise both
  the library and command plugin. A local path dependency does not prove that
  the published package can be consumed.
- Pass the supported Xcode checks, then compare read-only release status with
  App Store Connect for the adopting app. Verify an approved metadata update on
  an editable version, including read-back and a fresh dry run with no changes.
- Review the documented API, CLI, configuration, and safety guarantees in the
  [public API contract](public-api.md) and
  [versioning contract](../README.md#versioning-and-stability). Keep unsupported
  operations explicit and preserve the adopter's existing release process.

Keep real account results, unpublished metadata, and adoption decisions in the
adopting repository or private evidence storage. A successful package release
does not authorize an app submission or publication.

Before attaching a candidate build or submitting for review, use
[`build-feedback`](build-feedback.md) to inspect TestFlight crash and screenshot
feedback for that exact build. Counts do not decide release readiness; investigate
relevant reports in App Store Connect.
