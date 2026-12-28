"""Exercise the installed stdio interface without App Store Connect credentials."""

import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
metadata = Path(__file__).resolve().parents[2] / "Examples/ReleaseTools/AppStore/Metadata"


def exchange(method, params, request_id=None):
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if request_id is not None:
        message["id"] = request_id
    server.stdin.write(json.dumps(message) + "\n")
    server.stdin.flush()
    if request_id is None:
        return
    response = json.loads(server.stdout.readline())
    assert response["id"] == request_id and response["jsonrpc"] == "2.0", response
    return response


def timeout(signum, frame):
    raise TimeoutError("Timed out waiting for Apogee MCP")


signal.signal(signal.SIGALRM, timeout)
with tempfile.TemporaryDirectory() as directory:
    # A shared server must ignore an incidental configuration in its launch directory.
    Path(directory, "apogee.json").write_text("invalid")
    with subprocess.Popen(
        [binary, "mcp"], cwd=directory, env={}, text=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as server:
        signal.alarm(20)
        try:
            hello = exchange("initialize", {
                "protocolVersion": "2025-11-25", "capabilities": {},
                "clientInfo": {"name": "smoke", "version": "1"},
            }, 1)["result"]
            assert hello["protocolVersion"] == "2025-11-25"
            assert "tools" in hello["capabilities"]
            exchange("notifications/initialized", {})
            tools = exchange("tools/list", {}, 2)["result"]["tools"]
            version = subprocess.check_output([binary, "--version"], text=True, env={}).strip()
            assert version and hello["serverInfo"]["version"] == version
            assert len(tools) == 17
            subscription = next(tool for tool in tools if tool["name"] == "subscription-status")
            assert "product_id" in subscription["inputSchema"]["required"]
            for name in ("create-subscription", "sync-subscription"):
                schema = next(tool["inputSchema"] for tool in tools if tool["name"] == name)
                assert "config" in schema["required"]
                assert not {"apply", "plan_token", "allow_destructive"}.intersection(schema["properties"])
            report = exchange("tools/call", {"name": "doctor"}, 7)["result"]["structuredContent"]
            assert report["apogeeVersion"] == version
            assert report["configuration"] == "shared" and report["credentials"] == "missing"
            assert report["mcpAllowsApply"] is False and report["metadata"] == "not-checked"
            assert all("apply" not in tool["inputSchema"]["properties"] for tool in tools)
            unknown = exchange("tools/call", {"name": "unknown"}, 3)
            assert unknown["error"]["code"] == -32602
            denied = exchange("tools/call", {
                "name": "submit-for-review",
                "arguments": {"app_id": "example", "version": "1.0", "apply": True},
            }, 4)["result"]
            assert denied["isError"] and "disabled" in denied["content"][0]["text"]
            validation = exchange("tools/call", {
                "name": "validate-metadata", "arguments": {"metadata_path": str(metadata)},
            }, 5)["result"]
            expected = subprocess.check_output([
                binary, "validate-metadata", "--metadata-path", metadata, "--output", "json",
            ], cwd=metadata, env={})
            assert not validation["isError"]
            assert validation["structuredContent"] == json.loads(expected)
            assert json.loads(validation["content"][0]["text"]) == json.loads(expected)
            exchange("ping", {}, 6)

            # Fill the pipe while several responses are in flight. Each response
            # must occupy one complete line even after a partial write.
            identifiers = {letter * 320000 for letter in "abc"}
            for identifier in identifiers:
                server.stdin.write(json.dumps({
                    "jsonrpc": "2.0", "method": "ping", "id": identifier, "params": {},
                }) + "\n")
            server.stdin.flush()
            time.sleep(0.06)
            replies = [json.loads(server.stdout.readline()) for _ in identifiers]
            assert {reply["id"] for reply in replies} == identifiers
            assert all("result" in reply for reply in replies)
            server.stdin.close()
            assert server.wait(timeout=5) == 0
            assert server.stdout.read() == server.stderr.read() == ""
        finally:
            signal.alarm(0)
            if server.poll() is None:
                server.kill()
