#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/build/econaught"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

SANDBOX="$TMPDIR/sandbox"
mkdir -p "$SANDBOX/build"
cp -R "$ROOT/src" "$SANDBOX/src"
cp "$ROOT/elm.json" "$SANDBOX/elm.json"
cp "$BIN" "$SANDBOX/build/econaught"

DATA="$TMPDIR/data"

echo "[1/7] Endpoint+key (SSE + plain JSON), user/agent delineation, and /clear across restart..."
python3 - "$SANDBOX" "$DATA" << 'PYEOF'
import http.server, json, os, socketserver, subprocess, sys, threading

sandbox, data_dir = sys.argv[1], sys.argv[2]
bin_path = os.path.join(sandbox, "build", "econaught")
state = {"seen_msgs": [], "auth": []}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["auth"].append(self.headers.get("Authorization"))
        non_sys = [m for m in body.get("messages", []) if m.get("role") != "system"]
        state["seen_msgs"].append(non_sys)

        if len(state["seen_msgs"]) == 1:
            # Plain JSON response (non-SSE fallback)
            raw = json.dumps({"choices": [{"message": {"content": "Hello via plain JSON."}}]}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        else:
            raw = f'data: {json.dumps({"choices": [{"delta": {"content": "Fresh after clear!"}}]})}\n\ndata: [DONE]\n\n'.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "always"

# Run from /tmp to also verify auto rootDir discovery via selfBin
p1 = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "test-secret"],
    cwd="/tmp",
    input="remember alpha\n/clear\n",
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
assert p1.returncode == 10, f"expected 10, got {p1.returncode}\n{p1.stdout}\n{p1.stderr}"
assert "\x1b[1;32m▍\x1b[0m" in p1.stdout, f"missing green user bar: {p1.stdout!r}"
assert "--- econaught ---" in p1.stdout, f"missing agent delineation: {p1.stdout!r}"
assert "Hello via plain JSON." in p1.stdout
assert "[conversation cleared]" in p1.stdout
assert state["auth"][0] == "Bearer test-secret"

# Second run after /clear must start with empty persisted messages
p2 = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "test-secret"],
    cwd="/tmp",
    input="second turn\n",
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
srv.shutdown()
assert p2.returncode == 10, f"expected 10, got {p2.returncode}\n{p2.stdout}\n{p2.stderr}"
assert len(state["seen_msgs"][1]) == 1 and state["seen_msgs"][1][0]["content"] == "second turn", f"clear did not persist: {state['seen_msgs'][1]}"
print("  endpoint+key, plain JSON + SSE, delineation, /clear persistence: OK")
PYEOF

echo "[2/7] Unclosed shell fence rejection + HTTP error /retry without duplicate user turn..."
python3 - "$SANDBOX" "$TMPDIR/retry-data" << 'PYEOF'
import http.server, json, os, socketserver, subprocess, sys, threading

sandbox, data_dir = sys.argv[1], sys.argv[2]
bin_path = os.path.join(sandbox, "build", "econaught")
state = {"calls": 0, "msgs": []}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["calls"] += 1
        state["msgs"].append([m for m in body.get("messages", []) if m.get("role") != "system"])

        if state["calls"] == 1:
            self.send_response(503)
            self.end_headers()
            self.wfile.write(b"overloaded")
            return

        if state["calls"] == 2:
            # Unclosed ```sh fence at EOF must NOT execute!
            content = "Truncated:\n```sh\necho SHOULD_NOT_RUN"
        elif state["calls"] == 3:
            # DeepSeek DSML fallback must execute cleanly!
            content = '<｜DSML｜ calls>\n<｜DSML｜ invoke name="shell">\n<｜DSML｜ parameter name="command" string="true">echo DSML_FALLBACK_OK</｜DSML｜ parameter>\n</｜DSML｜ invoke>\n</｜DSML｜ calls>'
        else:
            content = "DSML done."
        raw = f'data: {json.dumps({"choices": [{"delta": {"content": content}}]})}\n\ndata: [DONE]\n\n'.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "never"

p = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "k"],
    input="hello\n/retry\nrun dsml\n",
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
srv.shutdown()
assert p.returncode == 10, f"expected 10, got {p.returncode}\n{p.stdout}\n{p.stderr}"
assert state["calls"] == 4, f"expected 4 calls, got {state['calls']}"
assert state["msgs"][1] == [{"role": "user", "content": "hello"}], f"duplicate user msg on retry: {state['msgs'][1]}"
assert "SHOULD_NOT_RUN\n[exit" not in p.stdout, f"unclosed fence executed!\n{p.stdout}"
assert "DSML_FALLBACK_OK" in p.stdout and "[exit 0]" in p.stdout, f"DSML fallback did not execute!\n{p.stdout}"
print("  unclosed fence rejected + /retry clean + DSML fallback: OK")
PYEOF

echo "[3/7] Self-upgrade rollback on broken Elm edit (including candidate-added file)..."
python3 - "$SANDBOX" "$TMPDIR/rollback-data" << 'PYEOF'
import http.server, json, os, socketserver, subprocess, sys, threading

sandbox, data_dir = sys.argv[1], sys.argv[2]
bin_path = os.path.join(sandbox, "build", "econaught")
state = {"calls": 0, "saw_rollback": False}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["calls"] += 1
        msgs = body.get("messages", [])
        if any("[self-modification rolled back; failed edits preserved in " in m.get("content", "") for m in msgs):
            state["saw_rollback"] = True

        if state["calls"] == 1:
            bad_path = os.path.join(sandbox, "src", "BrokenExtra.elm")
            main_path = os.path.join(sandbox, "src", "Main.elm")
            content = f"Breaking:\n```sh\necho 'INVALID' > '{bad_path}'\necho 'INVALID' >> '{main_path}'\n```"
        else:
            content = "Recovered cleanly."

        raw = f'data: {json.dumps({"choices": [{"delta": {"content": content}}]})}\n\ndata: [DONE]\n\n'.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "never"

p = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "k", "Break yourself"],
    input="",
    text=True,
    capture_output=True,
    env=env,
    timeout=60,
)
srv.shutdown()
assert p.returncode == 10, f"expected 10, got {p.returncode}\n{p.stdout}\n{p.stderr}"
assert state["saw_rollback"], f"missing rollback feedback!\n{p.stdout}\n{p.stderr}"
assert not os.path.exists(os.path.join(sandbox, "src", "BrokenExtra.elm")), "candidate-added file was not removed on rollback!"
print("  broken edit + candidate-added file rollback: OK")
PYEOF

echo "[4/7] Two consecutive single-binary hot-swaps (validates .prev atomic backup + good/ promotion)..."
python3 - "$SANDBOX" "$TMPDIR/swap-data" << 'PYEOF'
import http.server, json, os, socketserver, subprocess, sys, threading

sandbox, data_dir = sys.argv[1], sys.argv[2]
bin_path = os.path.join(sandbox, "build", "econaught")
state = {"calls": 0}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        _ = self.rfile.read(n)
        state["calls"] += 1
        main_path = os.path.join(sandbox, "src", "Main.elm")
        if state["calls"] == 1:
            content = (
                "Upgrade 1:\n```sh\n"
                f"python3 -c \"p='{main_path}'; s=open(p).read().replace('--- econaught ---', '--- econaught v2 ---'); open(p,'w').write(s)\"\n"
                "```"
            )
        elif state["calls"] == 2:
            content = (
                "Upgrade 2:\n```sh\n"
                f"python3 -c \"p='{main_path}'; s=open(p).read().replace('--- econaught v2 ---', '--- econaught v3 ---'); open(p,'w').write(s)\"\n"
                "```"
            )
        else:
            content = "Both hot-swaps succeeded!"

        raw = f'data: {json.dumps({"choices": [{"delta": {"content": content}}]})}\n\ndata: [DONE]\n\n'.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "never"

p = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "k", "Double upgrade"],
    input="",
    text=True,
    capture_output=True,
    env=env,
    timeout=120,
)
srv.shutdown()
assert p.returncode == 10, f"expected 10, got {p.returncode}\n{p.stdout}\n{p.stderr}"
assert p.stdout.count("hot-swapping...") == 2, f"expected 2 hot-swaps:\n{p.stdout}\n{p.stderr}"
assert "--- econaught v3 ---" in p.stdout, f"v3 banner missing:\n{p.stdout}"
assert "Both hot-swaps succeeded!" in p.stdout
print("  two consecutive single-binary hot-swaps: OK")
PYEOF

echo "[5/7] Missing eco compiler keeps source edits and reports CompileUnavailable..."
python3 - "$SANDBOX" "$TMPDIR/noeco-data" "$TMPDIR/empty-home" << 'PYEOF'
import http.server, json, os, socketserver, subprocess, sys, threading

sandbox, data_dir, empty_home = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(empty_home, exist_ok=True)
bin_path = os.path.join(sandbox, "build", "econaught")
state = {"calls": 0, "saw_unavail": False}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["calls"] += 1
        msgs = body.get("messages", [])
        if any("[eco compiler unavailable; source edits kept]" in m.get("content", "") for m in msgs):
            state["saw_unavail"] = True

        if state["calls"] == 1:
            main_path = os.path.join(sandbox, "src", "Main.elm")
            content = f"Edit without eco:\n```sh\necho '-- keep-me' >> '{main_path}'\n```"
        else:
            content = "Saw missing eco diagnostic."

        raw = f'data: {json.dumps({"choices": [{"delta": {"content": content}}]})}\n\ndata: [DONE]\n\n'.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["HOME"] = empty_home
env["ECO"] = "/nonexistent/eco"
env["PATH"] = "/usr/bin:/bin"
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "never"

p = subprocess.run(
    [bin_path, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "k", "Try edit"],
    input="",
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
srv.shutdown()
assert p.returncode == 10, f"expected 10, got {p.returncode}\n{p.stdout}\n{p.stderr}"
assert state["saw_unavail"], f"missing CompileUnavailable feedback!\n{p.stdout}\n{p.stderr}"
with open(os.path.join(sandbox, "src", "Main.elm")) as f:
    assert "-- keep-me" in f.read(), "source edits were wrongly rolled back when eco was unavailable!"
print("  missing eco keeps edits + reports diagnostic: OK")
PYEOF

echo "[6/7] Startup provider picker (Codex + Grok detection, custom URL + key saved 0600, auto-reused)..."
python3 - "$SANDBOX" "$TMPDIR/setup-data" "$TMPDIR/codex-home" << 'PYEOF'
import http.server, json, os, socketserver, stat, subprocess, sys, threading

sandbox, data_dir, codex_home = sys.argv[1], sys.argv[2], sys.argv[3]
os.makedirs(codex_home, exist_ok=True)
with open(os.path.join(codex_home, "auth.json"), "w") as f:
    json.dump({"access_token": "tok-codex-123", "account_id": "acc-1"}, f)

bin_path = os.path.join(sandbox, "build", "econaught")
state = {"auth": [], "models": []}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["auth"].append(self.headers.get("Authorization"))
        state["models"].append(body.get("model"))
        raw = json.dumps({"choices": [{"message": {"content": "Saved provider works!"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["CODEX_HOME"] = codex_home
env["XAI_API_KEY"] = "xai-test-key"
env["H_COLOR"] = "never"

# Run 1: --setup shows Codex (1), Grok (2), Custom (3); choose 3, enter URL, model, key, then chat!
setup_input = f"3\nhttp://127.0.0.1:{port}/v1/chat/completions\nmy-custom-model\nsuper-secret-key\nhello saved\n"
p1 = subprocess.run(
    [bin_path, "--setup"],
    input=setup_input,
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
assert p1.returncode == 10, f"expected 10, got {p1.returncode}\n{p1.stdout}\n{p1.stderr}"
assert "1) Codex (detected from ~/.codex/auth.json)" in p1.stdout, f"missing Codex choice:\n{p1.stdout}"
assert "2) Grok / xAI (detected from XAI_API_KEY)" in p1.stdout, f"missing Grok choice:\n{p1.stdout}"
assert "3) Custom endpoint URL + API key" in p1.stdout, f"missing Custom choice:\n{p1.stdout}"
assert "Saved provider works!" in p1.stdout

prov_file = os.path.join(data_dir, "provider.json")
assert os.path.exists(prov_file), "provider.json was not created!"
mode = stat.S_IMODE(os.stat(prov_file).st_mode)
assert mode == 0o600, f"expected 0600 perms on provider.json, got {oct(mode)}"

# Run 2: no flags at all -> loads saved provider.json directly without re-prompting!
p2 = subprocess.run(
    [bin_path],
    input="second call\n",
    text=True,
    capture_output=True,
    env=env,
    timeout=30,
)
srv.shutdown()
assert p2.returncode == 10, f"expected 10, got {p2.returncode}\n{p2.stdout}\n{p2.stderr}"
assert "Select a provider" not in p2.stdout, f"re-prompted even though provider.json exists:\n{p2.stdout}"
assert state["auth"] == ["Bearer super-secret-key", "Bearer super-secret-key"], f"unexpected auth: {state['auth']}"
assert state["models"] == ["my-custom-model", "my-custom-model"], f"unexpected models: {state['models']}"
print("  startup provider picker + 0600 storage + auto-reuse: OK")
PYEOF

echo "[7/7] Standalone binary (no src/ beside it): tiny prompt + --extract-source + self-upgrade..."
python3 - "$BIN" "$TMPDIR/standalone" << 'PYEOF'
import http.server, json, os, shutil, socketserver, subprocess, sys, threading

orig_bin, solo_dir = sys.argv[1], sys.argv[2]
os.makedirs(solo_dir, exist_ok=True)
solo_bin = os.path.join(solo_dir, "econaught")
shutil.copy2(orig_bin, solo_bin)
data_dir = os.path.join(solo_dir, ".econaught")
src_root = os.path.join(data_dir, "source")

state = {"calls": 0, "sys_prompts": []}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass

    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(n).decode("utf-8"))
        state["calls"] += 1
        sys_msg = body["messages"][0]["content"]
        state["sys_prompts"].append(sys_msg)

        if state["calls"] == 1:
            main_path = os.path.join(src_root, "src", "Main.elm")
            content = (
                "Extracting and upgrading myself:\n```sh\n"
                f"\"{solo_bin}\" --extract-source \"{src_root}\"\n"
                f"python3 -c \"p='{main_path}'; s=open(p).read().replace('--- econaught ---', '--- standalone upgraded ---'); open(p,'w').write(s)\"\n"
                "```"
            )
        else:
            content = "Standalone self-upgrade complete!"

        raw = json.dumps({"choices": [{"message": {"content": content}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = os.environ.copy()
env["ECONAUGHT_DATA_DIR"] = data_dir
env["H_COLOR"] = "never"

p = subprocess.run(
    [solo_bin, "--url", f"http://127.0.0.1:{port}/v1/chat/completions", "--key", "k", "Upgrade yourself"],
    cwd=solo_dir,
    input="",
    text=True,
    capture_output=True,
    env=env,
    timeout=120,
)
srv.shutdown()
assert p.returncode == 10, f"expected 10, got {p.returncode}\n{p.stdout}\n{p.stderr}"
assert len(state["sys_prompts"][0]) < 2000, f"system prompt too large ({len(state['sys_prompts'][0])} bytes)!"
assert "--extract-source" in state["sys_prompts"][0], f"missing extract hint:\n{state['sys_prompts'][0]}"
assert "hot-swapping..." in p.stdout, f"standalone hot-swap did not trigger:\n{p.stdout}\n{p.stderr}"
assert "--- standalone upgraded ---" in p.stdout, f"upgraded banner missing:\n{p.stdout}"
assert "Standalone self-upgrade complete!" in p.stdout
print(f"  standalone binary self-upgrade (sys prompt={len(state['sys_prompts'][0])}B): OK")
PYEOF

echo "ALL MINIMALIST SINGLE-BINARY TESTS PASSED!"
