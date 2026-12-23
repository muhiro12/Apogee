#!/bin/bash
set -euo pipefail

fail() { echo "$*" >&2; exit 1; }
replace=false
if [[ ${1:-} == --replace ]]; then
    replace=true
    shift
fi
[[ $# -ge 1 && $# -le 2 ]] || fail 'Usage: bash Tools/install.sh [--replace] <tag> [bin-directory]'
tag=$1
number='(0|[1-9][0-9]*)'
[[ $tag =~ ^$number\.$number\.$number$ ]] || fail 'Specify an exact major.minor.patch tag.'
directory=${2:-"$HOME/.local/bin"}
[[ $directory == /* ]] || directory="$PWD/$directory"
target="$directory/apogee"
check_destination() {
    [[ ! -L $target ]] || fail "Refusing to replace a symlink at $target"
    if [[ -e $target ]]; then
        [[ -f $target && $replace == true ]] || fail "Destination exists at $target. Check it before using --replace."
    fi
}
check_destination
cd "$(dirname "$0")/.."
revision=$(git rev-parse --verify "refs/tags/$tag^{commit}") || fail "Missing local tag $tag."
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT

# Build only the tagged tree. Local modifications must never carry a release identity.
git archive "$revision" | tar -x -C "$temporary"
cd "$temporary"
plutil -create xml1 Info.plist
plutil -insert ApogeeTag -string "$tag" Info.plist
plutil -insert ApogeeRevision -string "$revision" Info.plist
swift build -c release --product apogee --disable-automatic-resolution \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PWD/Info.plist"
binary="$(swift build -c release --show-bin-path)/apogee"
identity=$("$binary" version)
[[ $identity == "apogee $tag ($revision)" ]] || fail 'The built executable does not identify the selected release.'

mkdir -p "$directory"
staging=$(mktemp -d "$directory/.apogee.XXXXXXXX")
trap 'rm -rf "$temporary" "$staging"' EXIT
install -m 755 "$binary" "$staging/apogee"
check_destination
if [[ $replace == true ]]; then
    mv -f "$staging/apogee" "$target"
else
    ln "$staging/apogee" "$target"
fi
echo "Installed $identity at $target"
