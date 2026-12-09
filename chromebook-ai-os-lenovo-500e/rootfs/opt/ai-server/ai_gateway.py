#!/usr/bin/env python3
"""
ai_gateway.py — Password-protected Web Dashboard + Hugging Face Model Downloader
+ OpenAI-compatible Inference Gateway for ARM64 Lenovo Chromebooks.

Authentication:
  - Browser users: HTTP Basic Auth (any username + SERVER_PASSWORD)
  - API clients:   Authorization: Bearer <SERVER_PASSWORD> (or Basic Auth)
"""

import base64
import hmac
import http.client
import importlib.machinery
import importlib.util
import json
import logging
import os
import signal
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, Optional

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
log = logging.getLogger("ai-gateway")


def _load_ai_model_module():
    """Load /usr/local/bin/ai-model (or sibling relative path in dev/tests)."""
    candidates = [
        Path("/usr/local/bin/ai-model"),
        Path(__file__).resolve().parents[2] / "usr" / "local" / "bin" / "ai-model",
    ]
    for path in candidates:
        if path.is_file():
            loader = importlib.machinery.SourceFileLoader("ai_model_cli", str(path))
            spec = importlib.util.spec_from_loader(loader.name, loader)
            mod = importlib.util.module_from_spec(spec)
            loader.exec_module(mod)
            return mod
    raise RuntimeError("Could not locate ai-model module")


DASHBOARD_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>Chromebook AI Server</title>
<style>
  :root { --bg:#0f172a; --card:#1e293b; --muted:#94a3b8; --text:#f8fafc; --accent:#38bdf8; --ok:#22c55e; --err:#ef4444; }
  * { box-sizing:border-box; }
  body { margin:0; font-family:system-ui,-apple-system,sans-serif; background:var(--bg); color:var(--text); }
  header { padding:16px 24px; border-bottom:1px solid #334155; display:flex; justify-content:space-between; align-items:center; flex-wrap:wrap; gap:12px; }
  header h1 { margin:0; font-size:1.15rem; }
  .pill { background:#0ea5e922; color:var(--accent); border:1px solid #38bdf844; padding:4px 10px; border-radius:999px; font-size:0.82rem; }
  main { max-width:960px; margin:20px auto; padding:0 16px; display:grid; gap:20px; }
  .card { background:var(--card); border:1px solid #334155; border-radius:12px; padding:18px; }
  h2 { margin:0 0 12px; font-size:1rem; color:var(--accent); }
  .row { display:flex; gap:10px; flex-wrap:wrap; align-items:center; }
  input, select, textarea, button { background:#0f172a; color:var(--text); border:1px solid #475569; border-radius:8px; padding:9px 12px; font:inherit; }
  input, select { min-height:40px; }
  button { background:var(--accent); color:#0f172a; font-weight:600; border:none; cursor:pointer; }
  button.secondary { background:#334155; color:var(--text); }
  button.danger { background:var(--err); color:#fff; padding:6px 10px; font-size:0.85rem; }
  button:disabled { opacity:0.5; cursor:not-allowed; }
  #chat-log { height:300px; overflow-y:auto; background:#0b1220; border-radius:8px; padding:12px; margin-bottom:10px; display:flex; flex-direction:column; gap:10px; }
  .msg { padding:10px 12px; border-radius:8px; max-width:85%; white-space:pre-wrap; line-height:1.45; }
  .msg.user { align-self:flex-end; background:#0284c7; }
  .msg.assistant { align-self:flex-start; background:#1e293b; border:1px solid #334155; }
  .model-item { display:flex; justify-content:space-between; align-items:center; padding:10px 0; border-bottom:1px solid #334155; gap:10px; }
  .model-item:last-child { border-bottom:none; }
  .muted { color:var(--muted); font-size:0.86rem; }
  pre { background:#0b1220; padding:12px; border-radius:8px; overflow-x:auto; font-size:0.82rem; }
</style>
</head>
<body>
<header>
  <h1>Chromebook ARM64 AI Server</h1>
  <span class="pill" id="status-pill">Connecting...</span>
</header>
<main>
  <section class="card">
    <h2>1. Download Model from Hugging Face</h2>
    <div class="row">
      <input id="hf-repo" style="flex:2;min-width:240px" placeholder="e.g. Qwen/Qwen2.5-7B-Instruct-GGUF or bartowski/gemma-1.1-7b-it-GGUF" />
      <select id="hf-quant">
        <option value="Q4_K_M">Q4_K_M (8GB RAM)</option>
        <option value="Q3_K_M">Q3_K_M (Balanced)</option>
        <option value="Q2_K">Q2_K (4GB RAM)</option>
      </select>
      <button onclick="pullModel()">Download</button>
    </div>
    <div id="jobs-box" class="muted" style="margin-top:10px"></div>
    <div id="models-list" style="margin-top:12px"></div>
  </section>

  <section class="card">
    <h2>2. Chat</h2>
    <div class="row" style="margin-bottom:10px">
      <label class="muted" for="model-select">Model:</label>
      <select id="model-select" style="flex:1"></select>
      <button class="secondary" onclick="refreshAll()">Refresh</button>
    </div>
    <div id="chat-log"></div>
    <div class="row">
      <input id="prompt-input" style="flex:1" placeholder="Ask anything..." onkeydown="if(event.key==='Enter')sendChat()" />
      <button id="send-btn" onclick="sendChat()">Send</button>
    </div>
  </section>

  <section class="card">
    <h2>3. OpenAI-Compatible API Endpoint</h2>
    <p class="muted">Use your server password as the <code>Bearer</code> token from any app, script, or OpenAI SDK:</p>
    <pre id="api-snippet"></pre>
  </section>
</main>
<script>
const history = [];
async function refreshAll() {
  const [hRes, mRes, jRes] = await Promise.all([
    fetch('/health'),
    fetch('/v1/models'),
    fetch('/api/models/jobs')
  ]);
  const health = await hRes.json();
  const models = (await mRes.json()).data || [];
  const jobs = await jRes.json();

  document.getElementById('status-pill').textContent =
    health.active_model ? `Active: ${health.active_model}` : 'Idle (ready)';

  const sel = document.getElementById('model-select');
  const prev = sel.value;
  sel.innerHTML = models.map(m => `<option value="${m.id}">${m.id}${m.active ? ' (loaded)' : ''}</option>`).join('');
  if (prev && models.some(m => m.id === prev)) sel.value = prev;

  const listEl = document.getElementById('models-list');
  listEl.innerHTML = models.length
    ? models.map(m => `
        <div class="model-item">
          <div><strong>${m.id}</strong><div class="muted">${m.display_name || ''}</div></div>
          <button class="danger" onclick="deleteModel('${m.id}')">Remove</button>
        </div>`).join('')
    : '<div class="muted">No models downloaded yet. Enter a Hugging Face GGUF repo above to pull one.</div>';

  const jobEntries = Object.values(jobs);
  document.getElementById('jobs-box').innerHTML = jobEntries.map(j =>
    `<div>• <strong>${j.repo}</strong>: ${j.status} ${j.progress ? '(' + j.progress + ')' : ''} ${j.error ? '— ' + j.error : ''}</div>`
  ).join('');

  const origin = window.location.origin;
  const firstModel = models[0] ? models[0].id : 'qwen2.5-7b-instruct';
  document.getElementById('api-snippet').textContent =
`curl ${origin}/v1/chat/completions \\
  -H "Authorization: Bearer YOUR_SERVER_PASSWORD" \\
  -H "Content-Type: application/json" \\
  -d '{"model":"${firstModel}","messages":[{"role":"user","content":"Hello!"}]}'`;
}

async function pullModel() {
  const repo = document.getElementById('hf-repo').value.trim();
  const quant = document.getElementById('hf-quant').value;
  if (!repo) return;
  await fetch('/api/models/pull', {
    method: 'POST',
    headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({repo, quant})
  });
  document.getElementById('hf-repo').value = '';
  refreshAll();
}

async function deleteModel(id) {
  if (!confirm('Delete ' + id + '?')) return;
  await fetch('/api/models/' + encodeURIComponent(id), {method: 'DELETE'});
  refreshAll();
}

function appendMsg(role, text) {
  const div = document.createElement('div');
  div.className = 'msg ' + role;
  div.textContent = text;
  const logEl = document.getElementById('chat-log');
  logEl.appendChild(div);
  logEl.scrollTop = logEl.scrollHeight;
  return div;
}

async function sendChat() {
  const input = document.getElementById('prompt-input');
  const text = input.value.trim();
  const model = document.getElementById('model-select').value;
  if (!text || !model) return;
  input.value = '';
  history.push({role: 'user', content: text});
  appendMsg('user', text);
  const botEl = appendMsg('assistant', 'Thinking (loading model if needed)...');
  document.getElementById('send-btn').disabled = true;
  try {
    const res = await fetch('/v1/chat/completions', {
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: JSON.stringify({model, messages: history, max_tokens: 512})
    });
    const data = await res.json();
    const reply = data.choices?.[0]?.message?.content || data.error?.message || JSON.stringify(data);
    botEl.textContent = reply;
    history.push({role: 'assistant', content: reply});
  } catch (e) {
    botEl.textContent = 'Error: ' + e.message;
  } finally {
    document.getElementById('send-btn').disabled = false;
    refreshAll();
  }
}

refreshAll();
setInterval(refreshAll, 5000);
</script>
</body>
</html>
"""


class ModelManager:
    """Manages a single llama-server process and swaps models on demand."""

    def __init__(
        self,
        models_dir: Path,
        llama_bin: str = "/usr/local/bin/llama-server",
        llama_port: int = 8081,
        threads: int = 6,
        ctx_size: int = 4096,
        startup_timeout: int = 120,
    ) -> None:
        self.models_dir = models_dir
        self.llama_bin = llama_bin
        self.llama_port = llama_port
        self.threads = threads
        self.ctx_size = ctx_size
        self.startup_timeout = startup_timeout

        self._lock = threading.Lock()
        self._proc: Optional[subprocess.Popen] = None
        self._active_model: Optional[str] = None
        self.download_jobs: Dict[str, Dict[str, Any]] = {}

    def get_catalog(self) -> Dict[str, Dict[str, Any]]:
        manifest_path = self.models_dir / "manifest.json"
        if manifest_path.is_file():
            try:
                return json.loads(manifest_path.read_text(encoding="utf-8")).get("models", {})
            except Exception:
                pass
        discovered: Dict[str, Dict[str, Any]] = {}
        if self.models_dir.is_dir():
            for gguf in sorted(self.models_dir.glob("*.gguf")):
                discovered[gguf.stem] = {
                    "file": gguf.name,
                    "display_name": gguf.stem,
                    "owned_by": "local",
                }
        return discovered

    def list_models(self) -> list:
        now = int(time.time())
        result = []
        for model_id, meta in self.get_catalog().items():
            model_path = self.models_dir / meta["file"]
            result.append(
                {
                    "id": model_id,
                    "object": "model",
                    "created": now,
                    "owned_by": meta.get("owned_by", "local"),
                    "display_name": meta.get("display_name", model_id),
                    "preloaded": model_path.exists(),
                    "active": self._active_model == model_id,
                }
            )
        return result

    @property
    def active_model(self) -> Optional[str]:
        return self._active_model

    def _stop_locked(self) -> None:
        if self._proc is not None:
            log.info("Stopping llama-server (model=%s)", self._active_model)
            self._proc.terminate()
            try:
                self._proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self._proc.kill()
                self._proc.wait(timeout=5)
            self._proc = None
            self._active_model = None

    def _wait_ready_locked(self) -> None:
        deadline = time.monotonic() + self.startup_timeout
        health_url = f"http://127.0.0.1:{self.llama_port}/health"
        while time.monotonic() < deadline:
            if self._proc is not None and self._proc.poll() is not None:
                raise RuntimeError(f"llama-server exited with code {self._proc.returncode}")
            try:
                with urllib.request.urlopen(health_url, timeout=2) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                pass
            time.sleep(0.5)
        raise TimeoutError("Timed out waiting for llama-server")

    def ensure_model(self, model_id: str) -> str:
        catalog = self.get_catalog()
        if model_id not in catalog:
            raise KeyError(f"Unknown model '{model_id}'. Available: {list(catalog.keys())}")
        model_path = self.models_dir / catalog[model_id]["file"]
        if not model_path.exists():
            raise FileNotFoundError(f"Model file missing: {model_path}")

        with self._lock:
            if (
                self._active_model == model_id
                and self._proc is not None
                and self._proc.poll() is None
            ):
                return model_id

            self._stop_locked()
            cmd = [
                self.llama_bin,
                "--host", "127.0.0.1",
                "--port", str(self.llama_port),
                "--model", str(model_path),
                "--alias", model_id,
                "--threads", str(self.threads),
                "--ctx-size", str(self.ctx_size),
                "--parallel", "1",
            ]
            log.info("Loading model '%s'...", model_id)
            self._proc = subprocess.Popen(cmd)
            self._active_model = model_id
            self._wait_ready_locked()
            return model_id

    def start_hf_download(self, repo: str, quant: str = "Q4_K_M", hf_token: str = "") -> str:
        job_id = f"{repo}:{quant}"
        self.download_jobs[job_id] = {
            "repo": repo,
            "quant": quant,
            "status": "downloading",
            "progress": "0%",
            "error": None,
        }

        def _worker():
            try:
                ai_model = _load_ai_model_module()

                def _cb(fname, done, total):
                    if total > 0:
                        pct = f"{(done / total) * 100:.1f}% ({done // (1024*1024)}/{total // (1024*1024)} MB)"
                        self.download_jobs[job_id]["progress"] = pct

                model_id, _ = ai_model.pull_model(
                    repo,
                    quant=quant,
                    hf_token=hf_token,
                    models_dir=self.models_dir,
                    progress_cb=_cb,
                )
                self.download_jobs[job_id]["status"] = f"ready ({model_id})"
                self.download_jobs[job_id]["progress"] = "100%"
            except Exception as exc:
                self.download_jobs[job_id]["status"] = "failed"
                self.download_jobs[job_id]["error"] = str(exc)

        threading.Thread(target=_worker, daemon=True).start()
        return job_id

    def delete_model(self, model_id: str) -> bool:
        with self._lock:
            if self._active_model == model_id:
                self._stop_locked()
        ai_model = _load_ai_model_module()
        return ai_model.remove_model(model_id, models_dir=self.models_dir)

    def shutdown(self) -> None:
        with self._lock:
            self._stop_locked()


def check_password(auth_header: str, expected_password: str) -> bool:
    """Accept either Bearer <password> OR HTTP Basic Auth (any user + password)."""
    if not expected_password:
        return True
    if not auth_header:
        return False
    if auth_header.startswith("Bearer "):
        token = auth_header[len("Bearer "):].strip()
        return hmac.compare_digest(token, expected_password)
    if auth_header.startswith("Basic "):
        try:
            decoded = base64.b64decode(auth_header[len("Basic "):].strip()).decode("utf-8")
            _, pwd = decoded.split(":", 1)
            return hmac.compare_digest(pwd, expected_password)
        except Exception:
            return False
    return False


def make_handler(
    manager: ModelManager,
    server_password: str,
    hf_token: str,
    inference_lock: threading.Lock,
):
    class GatewayHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            log.info("%s - %s", self.client_address[0], fmt % args)

        def _send_json(self, status: int, payload: Any) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Access-Control-Allow-Origin", "*")
            self.end_headers()
            self.wfile.write(body)

        def _send_unauthorized(self) -> None:
            body = json.dumps({"error": {"message": "Authentication required"}}).encode("utf-8")
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Chromebook AI Server"')
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _is_authed(self) -> bool:
            return check_password(self.headers.get("Authorization", ""), server_password)

        def do_OPTIONS(self) -> None:
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self) -> None:
            if self.path == "/health":
                self._send_json(
                    200,
                    {
                        "status": "ok",
                        "active_model": manager.active_model,
                        "available_models": list(manager.get_catalog().keys()),
                    },
                )
                return

            if not self._is_authed():
                self._send_unauthorized()
                return

            if self.path in ("/", "/index.html"):
                body = DASHBOARD_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if self.path == "/v1/models":
                self._send_json(200, {"object": "list", "data": manager.list_models()})
                return

            if self.path == "/api/models/jobs":
                self._send_json(200, manager.download_jobs)
                return

            self._send_json(404, {"error": {"message": f"Not found: {self.path}"}})

        def do_DELETE(self) -> None:
            if not self._is_authed():
                self._send_unauthorized()
                return
            if self.path.startswith("/api/models/"):
                model_id = self.path[len("/api/models/"):]
                ok = manager.delete_model(model_id)
                self._send_json(200 if ok else 404, {"deleted": ok, "id": model_id})
                return
            self._send_json(404, {"error": {"message": "Not found"}})

        def do_POST(self) -> None:
            if not self._is_authed():
                self._send_unauthorized()
                return

            length = int(self.headers.get("Content-Length", "0"))
            raw_body = self.rfile.read(length)
            try:
                req_json = json.loads(raw_body.decode("utf-8"))
            except json.JSONDecodeError:
                self._send_json(400, {"error": {"message": "Invalid JSON"}})
                return

            if self.path == "/api/models/pull":
                repo = (req_json.get("repo") or "").strip()
                quant = (req_json.get("quant") or "Q4_K_M").strip()
                if not repo:
                    self._send_json(400, {"error": {"message": "Missing 'repo' field"}})
                    return
                job_id = manager.start_hf_download(repo, quant=quant, hf_token=hf_token)
                self._send_json(202, {"status": "started", "job_id": job_id})
                return

            if self.path not in ("/v1/chat/completions", "/v1/completions"):
                self._send_json(404, {"error": {"message": f"Unsupported: {self.path}"}})
                return

            catalog = manager.get_catalog()
            requested_model = req_json.get("model") or (next(iter(catalog.keys()), ""))
            is_stream = bool(req_json.get("stream", False))

            with inference_lock:
                try:
                    manager.ensure_model(requested_model)
                except KeyError as exc:
                    self._send_json(404, {"error": {"message": str(exc)}})
                    return
                except FileNotFoundError as exc:
                    self._send_json(503, {"error": {"message": str(exc)}})
                    return
                except Exception as exc:
                    self._send_json(500, {"error": {"message": f"Model load error: {exc}"}})
                    return

                self._proxy_to_llama(raw_body, is_stream)

        def _proxy_to_llama(self, raw_body: bytes, is_stream: bool) -> None:
            conn = http.client.HTTPConnection("127.0.0.1", manager.llama_port, timeout=300)
            try:
                conn.request(
                    "POST",
                    self.path,
                    body=raw_body,
                    headers={"Content-Type": "application/json"},
                )
                resp = conn.getresponse()
                if is_stream:
                    self.send_response(resp.status)
                    self.send_header("Content-Type", resp.getheader("Content-Type", "text/event-stream"))
                    self.send_header("Cache-Control", "no-cache")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    while True:
                        chunk = resp.read(1024)
                        if not chunk:
                            break
                        self.wfile.write(chunk)
                        self.wfile.flush()
                    self.close_connection = True
                else:
                    data = resp.read()
                    self.send_response(resp.status)
                    self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
            except Exception as exc:
                self._send_json(502, {"error": {"message": f"Upstream error: {exc}"}})
            finally:
                conn.close()

    return GatewayHandler


def main() -> None:
    host = os.environ.get("GATEWAY_HOST", "127.0.0.1")
    port = int(os.environ.get("GATEWAY_PORT", "8080"))
    server_password = os.environ.get("SERVER_PASSWORD", "")
    hf_token = os.environ.get("HF_TOKEN", "")
    models_dir = Path(os.environ.get("MODELS_DIR", "/opt/ai-server/models"))
    llama_port = int(os.environ.get("LLAMA_PORT", "8081"))
    threads = int(os.environ.get("LLAMA_THREADS", "6"))
    ctx_size = int(os.environ.get("LLAMA_CTX_SIZE", "4096"))

    manager = ModelManager(
        models_dir=models_dir,
        llama_port=llama_port,
        threads=threads,
        ctx_size=ctx_size,
    )
    server = ThreadingHTTPServer(
        (host, port),
        make_handler(manager, server_password, hf_token, threading.Lock()),
    )

    def handle_signal(signum, _frame):
        log.info("Shutting down on signal %d", signum)
        manager.shutdown()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    log.info("Chromebook AI Gateway listening on http://%s:%d", host, port)
    server.serve_forever()


if __name__ == "__main__":
    main()
