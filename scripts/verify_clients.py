import argparse, json, pathlib, select, statistics, subprocess, time, tomllib

parser = argparse.ArgumentParser(
    description="Verify local MCP registrations and stdio tool discovery without sending desktop data."
)
parser.add_argument(
    "--preview",
    type=pathlib.Path,
    help="Test a preview bridge instead of requiring a running installed app",
)
preview = parser.parse_args().preview
root = pathlib.Path.home()
host = "/Applications/Blueski.app/Contents/MacOS/blueski-mcp"
clients = [
    ("Claude Code", ".claude.json", "mcpServers"),
    ("Antigravity", ".gemini/config/mcp_config.json", "mcpServers"),
    ("Codex", ".codex/config.toml", "mcp_servers"),
]


def test_stdio(binary: str, client_name: str, live: bool) -> None:
    p = subprocess.Popen(
        [binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
    )
    def call(method: str, params: dict | None = None) -> dict:
        msg = {"jsonrpc": "2.0", "id": 7, "method": method, "params": params or {}}
        p.stdin.write(json.dumps(msg) + "\n")
        p.stdin.flush()
        if not select.select([p.stdout], [], [], 5)[0]:
            raise RuntimeError(f"{method} timed out")
        reply = json.loads(p.stdout.readline())
        if "result" not in reply:
            raise RuntimeError(f"{method} returned an MCP error")
        return reply["result"]

    try:
        init = call(
            "initialize",
            {
                "protocolVersion": "2025-11-25",
                "clientInfo": {"name": client_name, "version": "1.0"},
                "capabilities": {},
            },
        )
        if init["protocolVersion"] != "2025-11-25":
            raise RuntimeError("Unexpected protocol version")
        tools = {item["name"] for item in call("tools/list")["tools"]}
        if len(tools) != 15 or not {
            "blueski_point",
            "blueski_drag",
            "blueski_wait_for_change",
        } <= tools:
            raise RuntimeError("Expected 15 Blueski tools. Rebuild the installed bridge.")
        if not live:
            return
        result = call("tools/call", {"name": "blueski_status", "arguments": {}})
        if result.get("isError", True):
            raise RuntimeError("15 tools discovered, app offline. Open Blueski and enable Settings → Privacy → Allow agent requests via MCP.")
        if client_name == "Codex":
            times = []
            for _ in range(500):
                t = time.perf_counter_ns()
                call("tools/list")
                times.append((time.perf_counter_ns() - t) / 1000)
            print(
                "500 warm tools/list round trips in microseconds",
                statistics.median(times),
                sorted(times)[474],
            )
    finally:
        p.stdin.close()
        try:
            p.wait(timeout=2)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()


checked = 0
failed = 0
for client, rel_path, key in clients:
    f = root / rel_path
    if not f.exists():
        print(f"{client}: skipped ({f} not found)")
        continue
    try:
        data = tomllib.loads(f.read_text()) if rel_path.endswith("toml") else json.loads(f.read_text())
    except (OSError, ValueError):
        print(f"{client}: unable to read or parse configuration")
        failed += 1
        continue
    section = data.get(key) or {}
    if "blueski" not in section:
        print(f"{client}: skipped (no 'blueski' entry in {f})")
        continue
    config = section["blueski"]
    if not isinstance(config, dict) or config.get("command") != host or config.get("args", []) not in [[], None]:
        print(f"{client}: incorrect command. Expected {host} without arguments.")
        failed += 1
        continue
    binary = str(preview.resolve()) if preview else host
    try:
        test_stdio(binary, client, live=preview is None)
    except (RuntimeError, OSError, ValueError, KeyError) as error:
        print(f"{client}: {error}")
        failed += 1
        continue
    checked += 1
    if preview:
        print(client, "registered for installed app, preview discovery passed (simulated client)")
    else:
        print(client, "configured executable passed discovery and app connection")

if failed:
    raise SystemExit(f"{failed} registration checks failed. {checked} passed.")
if checked == 0:
    if preview:
        test_stdio(str(preview.resolve()), "PreviewClient", live=False)
        print("No local MCP client configs found; standalone preview stdio discovery passed.")
    else:
        raise SystemExit("No local MCP client registrations found for 'blueski'. See docs/INTEGRATIONS.md.")
