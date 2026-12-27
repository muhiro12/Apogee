import Foundation
import PackagePlugin

@main
struct ApogeeBuildInfo: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        // Tags can change without any source file changing. Never inspect a
        // consumer's enclosing checkout when building a source archive.
        let script = #"""
        set -eu
        cd "$1"
        version=development
        if test -e .git && revision=$(/usr/bin/git rev-parse --short=12 HEAD 2>/dev/null); then
            version="development-$revision"
            tag=$(/usr/bin/git describe --tags --exact-match HEAD 2>/dev/null || true)
            if ! changes=$(/usr/bin/git --no-optional-locks status --porcelain -- Package.swift Package.resolved Sources Plugins) ||
                test -n "$changes"; then
                version="$version-dirty"
            elif printf '%s\n' "$tag" | /usr/bin/grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; then
                version=$tag
            fi
        fi
        source="enum BuildInfo { static let version = \"$version\" }"
        if ! test -f "$2/BuildInfo.swift" || test "$source" != "$(cat "$2/BuildInfo.swift")"; then
            printf '%s\n' "$source" > "$2/BuildInfo.swift"
        fi
        """#
        return [.prebuildCommand(
            displayName: "Identify the Apogee build",
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "apogee-version", context.package.directoryURL.path, context.pluginWorkDirectoryURL.path],
            outputFilesDirectory: context.pluginWorkDirectoryURL
        )]
    }
}
