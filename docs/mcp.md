# Local MCP server

Use the [shared executable](../README.md#shared-cli) with a trusted MCP client.
The client starts `apogee mcp` over standard I/O and closes stdin to stop it.
No network listener, running app or open repository is required. The MCP
adapter is provisional. Its server version matches `apogee --version`.

## Connect and check

For Codex, run this once after installation. Other clients can use the same
absolute executable path and the argument `mcp`.

```sh
codex mcp add apogee -- "$(command -v apogee)" mcp
```

For a [private credential file](../README.md#private-credential-file), append
`--credentials-file` and the absolute path after `mcp` in the launch command.
Only the launcher can select this file. The server never accepts a credential
file as a tool argument. It loads the selected JSON and key once at startup.
Restart after changing either file, including after correcting a load error.
Offline checks remain available when loading fails.

Reconnect the client and ask it to list Apogee tools. Try an offline call
using the absolute directory that contains the locale folders.

```json
{
  "name": "validate-metadata",
  "arguments": {
    "metadata_path": "/path/to/AppStore/Metadata/2.0",
    "release_notes_only": true
  }
}
```

For remote operations, supply [credentials](../README.md#authentication)
in the server process environment. Client launch environments can differ
from a login shell. Keep keys and secret values out of prompts, tool arguments
and version control. Prefer a protected key file over copying key material.
Supply exactly one of `app_id` and `bundle_id` on each remote call.

```json
{
  "name": "release-status",
  "arguments": {
    "bundle_id": "com.example.app",
    "version": "2.0",
    "platform": "IOS"
  }
}
```

To fix one app for a session, configure the launch command as
`apogee mcp --apogee-config /path/to/apogee.json`. The server loads that
trusted file once. When it provides an app ID or bundle ID, the server
reports the target during initialization and rejects per-call overrides.
The app ID takes precedence. Restart after changing the file. Configuration
paths resolve beside the file. Tool path arguments must be absolute.
Without a launch configuration, the server ignores the working directory's
`apogee.json` and requires explicit input paths.

## Inspect a deployment

Call `doctor` with no arguments to check local credential availability and
whether this session permits explicit apply. A shared server skips metadata
unless given an absolute `metadata_path`. A configured server can expand
`{version}` in input paths using the tool's `version`. To confirm read access,
set `check_remote` to true and identify the app as for other remote calls.

For `release-status`, pass `all_platforms: true` and omit `platform` to check
one version across all supported platforms. Inspect each result and the
list of missing platforms separately.

## Monthly subscriptions

Call `create-subscription` or `sync-subscription` with the absolute path to
the [subscription JSON](subscriptions.md) in `config` and the usual app
selection. Preview each step separately. On a write-enabled server, pass
`apply: true` with the corresponding `plan_token` after approval.
A decrease requires `allowDecreases` in the file. For decreases and territory
removals also supply `allow_destructive: true`. The server cannot override
conflicting schedules or raise existing subscribers' prices.

## Plan and apply

The [release operations](public-api.md#cli-and-configuration) use their
CLI names. Inspect `tools/list` for the current session's arguments. Options
use snake case, such as `build_version`. Omit `apply` to plan. Results use the
CLI JSON or metadata snapshot as both `structuredContent` and JSON text.
Screenshot `progress` goes to stderr. Calls run one at a time. Wait for a
result before requesting another operation.

Only enable remote writes for a client trusted to operate the target apps.
For a write-enabled session, append `--allow-apply` to the server launch
arguments. This exposes `apply` on mutation tools. The client can then
write or submit for review by sending `"apply": true`. Apogee does not
display a separate approval prompt. Configure client confirmation before
enabling writes. Review the exact target and plan before approving each
change. Review submission is a separate operation.

- Destructive changes require `allow_destructive: true` and the matching
  dry-run `plan_token`. Screenshot apply also requires a private
  `recovery_path`. Keep that directory for recovery.
- Webhook secrets are unavailable by default. Repeat
  `--webhook-secret-env WEBHOOK_SECRET` with each permitted variable name.
  Only allow dedicated webhook secrets. Review the endpoint and the
  complete desired list before applying.
- Remote write protection does not sandbox local files. A trusted client
  can read release inputs and request local exports via `save_to` and
  `export_path`. Treat metadata, feedback and recovery files as private.
  The server runs with the launching user's file permissions.
- Tool failures return `isError` and a diagnostic. A failed, cancelled or
  disconnected call can leave partial changes. Read back the current state
  and check local files before retrying.
