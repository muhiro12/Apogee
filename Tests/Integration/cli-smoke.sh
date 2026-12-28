#!/bin/bash
set -euo pipefail

repository_root="$(cd "$(dirname "$0")/../.." && pwd)"
binary="${1:?Pass the path to the built apogee executable}"
binary="$(cd "$(dirname "$binary")" && pwd)/$(basename "$binary")"
temporary_directory="$(mktemp -d)"
trap 'rm -rf "$temporary_directory"' EXIT

"$binary" --help > "$temporary_directory/help.txt"
for command in create-subscription sync-subscription; do
    "$binary" "$command" --help > "$temporary_directory/$command-help.txt"
    grep -q -- '--config' "$temporary_directory/$command-help.txt"
    grep -q -- '--plan-token' "$temporary_directory/$command-help.txt"
done
"$binary" release-status --help > "$temporary_directory/status-help.txt"
"$binary" read-metadata --help > "$temporary_directory/metadata-help.txt"
"$binary" update-screenshots --help > "$temporary_directory/screenshots-help.txt"
for option in recovery-path originals-path allow-destructive plan-token progress; do
    grep -q -- "--$option" "$temporary_directory/screenshots-help.txt"
done
"$binary" update-version-settings --help > "$temporary_directory/settings-help.txt"
for option in copyright release-type earliest-release-date; do
    grep -q -- "--$option" "$temporary_directory/settings-help.txt"
done
if "$binary" update-version-settings --version 2.0 --release-type MANUAL --earliest-release-date 2100-01-01T00:00:00Z --output json > "$temporary_directory/settings-out.txt" 2> "$temporary_directory/settings-error.txt"; then
    echo 'Invalid release settings unexpectedly succeeded.' >&2
    exit 1
fi
test ! -s "$temporary_directory/settings-out.txt"
grep -q 'Only SCHEDULED requires' "$temporary_directory/settings-error.txt"
"$binary" create-version --help > "$temporary_directory/create-help.txt"
grep -q 'manual release' "$temporary_directory/create-help.txt"
"$binary" validate-metadata \
  --apogee-config "$repository_root/Examples/ReleaseTools/apogee.json" \
  --release-notes-only > "$temporary_directory/validation.txt"
grep -q 'en-US' "$temporary_directory/validation.txt"
grep -q '\[ja\]' "$temporary_directory/validation.txt"

if "$binary" update-metadata --version 1.2.3 --apply --dry-run > "$temporary_directory/conflict.txt" 2>&1; then
    echo 'Conflicting execution flags unexpectedly succeeded.' >&2
    exit 1
fi
grep -q 'Use either --dry-run or --apply' "$temporary_directory/conflict.txt"

if "$binary" create-version --version 2.0 --apply --dry-run > "$temporary_directory/create-conflict.txt" 2>&1; then
    echo 'Version creation unexpectedly accepted conflicting execution flags.' >&2
    exit 1
fi
grep -q 'Use either --dry-run or --apply' "$temporary_directory/create-conflict.txt"

for option in release-type earliest-release-date; do
    grep -q -- "--$option" "$temporary_directory/create-help.txt"
done
if "$binary" create-version --version 2.0 --release-type AFTER_APPROVAL --earliest-release-date 2100-01-01T00:00:00Z --output json > "$temporary_directory/create-out.txt" 2> "$temporary_directory/create-error.txt"; then
    echo 'Version creation unexpectedly accepted an invalid release policy.' >&2
    exit 1
fi
test ! -s "$temporary_directory/create-out.txt"
grep -q 'Only SCHEDULED requires' "$temporary_directory/create-error.txt"

if "$binary" release-status --version 1.2.3 --apply > "$temporary_directory/status-apply.txt" 2>&1; then
    echo 'The read-only status command unexpectedly accepted --apply.' >&2
    exit 1
fi
grep -q 'Unknown option' "$temporary_directory/status-apply.txt"

for mode in --apply --dry-run; do
    if "$binary" read-metadata --version 1.2.3 "$mode" > "$temporary_directory/metadata-mode.txt" 2>&1; then
        echo 'The read-only metadata command unexpectedly accepted an execution mode.' >&2
        exit 1
    fi
    grep -q 'Unknown option' "$temporary_directory/metadata-mode.txt"
done

mkdir "$temporary_directory/empty-metadata"
if "$binary" validate-metadata --metadata-path "$temporary_directory/empty-metadata" > "$temporary_directory/empty.txt" 2>&1; then
    echo 'Empty metadata unexpectedly passed validation.' >&2
    exit 1
fi
grep -q 'No metadata files matched' "$temporary_directory/empty.txt"

"$binary" validate-metadata \
  --apogee-config "$repository_root/Examples/ReleaseTools/apogee.json" \
  --output json > "$temporary_directory/validation.json" 2> "$temporary_directory/json-stderr.txt"
test ! -s "$temporary_directory/json-stderr.txt"
python3 - "$temporary_directory/validation.json" <<'PY'
import json
import sys
with open(sys.argv[1]) as stream:
    result = json.load(stream)
assert result['schemaVersion'] == 1
assert result['kind'] == 'release-plan'
assert result['command'] == 'validate-metadata'
assert result['mode'] == 'local'
assert result['target'] is None
assert result['requestedTarget'] is None
assert result['plan']['plannedMutationCount'] == 0
assert not result['plan']['hasChanges']
assert result['verification']['status'] == 'performed'
assert {item['locale'] for item in result['verification']['checks']} == {'en-US', 'ja'}
assert all(item['scope'] == 'local-validation' for item in result['verification']['checks'])
PY

assert_json_failure() {
    if "$binary" "$@" > "$temporary_directory/failure.json" 2> "$temporary_directory/failure-stderr.txt"; then
        echo 'A failing JSON invocation unexpectedly succeeded.' >&2
        exit 1
    fi
    test ! -s "$temporary_directory/failure.json"
    test -s "$temporary_directory/failure-stderr.txt"
}
assert_json_failure validate-metadata --metadata-path "$temporary_directory/empty-metadata" --output json
assert_json_failure validate-metadata --output invalid
assert_json_failure release-status --version 1.0 --all-platforms --platform IOS --output json
assert_json_failure doctor --apply
assert_json_failure sync-subscription --config example.json --dry-run --apply
assert_json_failure create-subscription --app-id example --apply
assert_json_failure subscription-status --app-id example --product-id example.monthly --apply
grep -q "Unknown option '--apply'" "$temporary_directory/failure-stderr.txt"
if env -i ASC_KEY_ID=example ASC_ISSUER_ID=example ASC_PRIVATE_KEY_PATH="$temporary_directory/private-sentinel.p8" \
    "$binary" doctor --check-remote --app-id example --output json \
    > "$temporary_directory/doctor-out.txt" 2> "$temporary_directory/doctor-error.txt"; then
    echo 'A missing credential unexpectedly passed the remote check.' >&2
    exit 1
fi
test ! -s "$temporary_directory/doctor-out.txt"
grep -q 'Cannot load team credentials' "$temporary_directory/doctor-error.txt"
if grep -q 'private-sentinel' "$temporary_directory/doctor-error.txt"; then
    echo 'A diagnostic exposed the key path.' >&2
    exit 1
fi
assert_json_failure doctor --check-remote --app-id example --credentials-file "$temporary_directory/missing.json"
mkdir -p "$temporary_directory/Metadata/2.0/ja"
echo 'Example' > "$temporary_directory/Metadata/2.0/ja/description.txt"
echo '{"metadataPath":"Metadata/{version}"}' > "$temporary_directory/apogee.json"
assert_json_failure validate-metadata --apogee-config "$temporary_directory/apogee.json"
assert_json_failure validate-metadata --apogee-config "$temporary_directory/apogee.json" --version ../other
"$binary" validate-metadata --apogee-config "$temporary_directory/apogee.json" --version 2.0 >/dev/null
"$binary" validate-metadata --apogee-config "$temporary_directory/apogee.json" \
  --metadata-path "$temporary_directory/Metadata/2.0" >/dev/null
env -i "$binary" doctor --apogee-config "$temporary_directory/apogee.json" --version 2.0 --output json \
  > "$temporary_directory/diagnostics.json"
python3 - "$temporary_directory/diagnostics.json" <<'PYTHON'
import json
import sys
with open(sys.argv[1]) as stream:
    result = json.load(stream)
assert result["mode"] == "local" and result["credentials"] == "missing"
assert result["metadata"] == "valid" and result["locales"] == ["ja"]
assert result["configuration"] == "file" and result["target"] is None
PYTHON
assert_json_failure create-version --version 2.0 --apply --dry-run --output json
assert_json_failure release-status --version 2.0 --app-id EXAMPLE_APP_ID \
  --apogee-config "$temporary_directory/missing.json" --output json
assert_json_failure build-feedback --version 2.0 --build-version 42 --output json \
  --apogee-config "$temporary_directory/missing.json"
assert_json_failure build-feedback --version 2.0 --build-version 42 --apply
assert_json_failure update-screenshots --version 2.0 --progress --output json \
  --apogee-config "$temporary_directory/missing.json"
python3 "$repository_root/Tests/Integration/mcp-smoke.py" "$binary"
echo 'CLI smoke checks passed without App Store Connect requests.'
