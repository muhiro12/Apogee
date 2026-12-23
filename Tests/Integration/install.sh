#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/../.."
temporary=$(mktemp -d)
trap 'rm -rf "$temporary"' EXIT
repository="$temporary/repository"
destination="$temporary/shared bin"
mkdir "$repository"
git ls-files -z Package.swift Package.resolved Sources Plugins Tests | tar -cf - --null -T - | tar -xf - -C "$repository"
mkdir "$repository/Tools"
cp Tools/install.sh "$repository/Tools/"
cd "$repository"
git init --quiet
git add .
git -c user.name=Test -c user.email=test@example.invalid -c commit.gpgsign=false commit --quiet -m 'Test fixture'
git -c tag.gpgsign=false tag 9.8.7
revision=$(git rev-parse HEAD)
echo 'Invalid Swift outside the tag' >> Package.swift

expect_failure() {
    if bash Tools/install.sh "$@" > "$temporary/error.txt" 2>&1; then
        echo 'Unexpected installation success.' >&2
        exit 1
    fi
}
expect_failure main "$destination"
expect_failure 9.8.6 "$destination"
test ! -e "$destination/apogee"
mkdir "$destination"
echo original > "$destination/apogee"
expect_failure 9.8.7 "$destination"
test "$(cat "$destination/apogee")" = original
mv "$destination/apogee" "$temporary/original"
ln -s "$temporary/original" "$destination/apogee"
expect_failure --replace 9.8.7 "$destination"
test -L "$destination/apogee"
unlink "$destination/apogee"

bash Tools/install.sh 9.8.7 "$destination"
cd "$temporary"
identity=$("$destination/apogee" version)
test "$identity" = "apogee 9.8.7 ($revision)"
echo 'Installed CLI identifies the exact tag outside the checkout.'
