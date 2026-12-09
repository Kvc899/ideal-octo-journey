#!/usr/bin/env bash
# ==============================================================================
# convert-to-ai-os.sh — Zero-USB In-Place Installer for Chromebook AI Server OS
#
# Run directly on your Lenovo 500e Yoga Chromebook Gen 4 (Ubuntu/Debian/Mint).
# Converts your current Linux install cleanly into the headless Chromebook AI
# Server OS (live tty1 Cloudflare URL status screen, llama.cpp, ai-model HF
# downloader, password-protected Web UI + OpenAI API, zram, lid-close awake).
# ==============================================================================
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Please run as root: sudo bash $0" >&2
  exit 1
fi

clear
cat <<'BANNER'
========================================================================
   Chromebook AI Server OS — Zero-USB In-Place Installer (x86_64)
========================================================================
This converts your current Linux installation into the standalone
headless Chromebook AI Server OS without needing a USB drive:
  • Disables desktop GUI on boot (frees RAM for Qwen 7B & Gemma 7B)
  • Installs llama-server (Intel x86_64), cloudflared, and ai-model CLI
  • Sets up password-protected Web UI + OpenAI-compatible API
  • Replaces tty1 with the live Cloudflare HTTPS URL status screen
========================================================================
BANNER
echo ""

SERVER_PASSWORD=""
while [[ -z "${SERVER_PASSWORD}" ]]; do
  read -r -s -p "1/3 Choose a server password (locks Web UI & API): " SERVER_PASSWORD
  echo ""
  if [[ ${#SERVER_PASSWORD} -lt 6 ]]; then
    echo "Please use at least 6 characters."
    SERVER_PASSWORD=""
  fi
done

read -r -p "2/3 Hugging Face repos to preload [Qwen/Qwen2.5-7B-Instruct-GGUF,bartowski/gemma-1.1-7b-it-GGUF]: " PRELOAD_MODELS
PRELOAD_MODELS="${PRELOAD_MODELS:-Qwen/Qwen2.5-7B-Instruct-GGUF,bartowski/gemma-1.1-7b-it-GGUF}"

read -r -p "    Quantization (Q4_K_M for 8GB RAM, Q2_K for 4GB RAM) [Q4_K_M]: " MODEL_QUANT
MODEL_QUANT="${MODEL_QUANT:-Q4_K_M}"

read -r -p "3/3 Cloudflare Tunnel token (press Enter for instant free trycloudflare.com URL): " CF_TOKEN

echo ""
echo "[1/7] Installing required packages..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates curl git cmake build-essential pkg-config \
  libcurl4-openssl-dev python3 zram-tools ufw jq openssh-server

echo "[2/7] Configuring zram swap, hostname, and lid-close stay-awake..."
hostnamectl set-hostname chromebook-ai 2>/dev/null || echo "chromebook-ai" > /etc/hostname

cat > /etc/default/zramswap <<EOF
ALGO=zstd
PERCENT=75
PRIORITY=100
EOF
systemctl enable --now zramswap || true

cat > /etc/sysctl.d/99-ai-server.conf <<EOF
vm.swappiness=100
vm.vfs_cache_pressure=50
EOF
sysctl --system >/dev/null 2>&1 || true

mkdir -p /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/99-server-lid.conf <<EOF
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
# logind lid config applies automatically on reboot

echo "[3/7] Compiling llama.cpp (llama-server) for Intel x86_64..."
rm -rf /tmp/llama.cpp
git clone --depth 1 https://github.com/ggml-org/llama.cpp.git /tmp/llama.cpp
cmake -S /tmp/llama.cpp -B /tmp/llama.cpp/build \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_SERVER=ON
cmake --build /tmp/llama.cpp/build --target llama-server -j"$(nproc)"
install -m 0755 /tmp/llama.cpp/build/bin/llama-server /usr/local/bin/llama-server
rm -rf /tmp/llama.cpp

echo "[4/7] Installing cloudflared (amd64)..."
curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64" \
  -o /usr/local/bin/cloudflared
chmod 0755 /usr/local/bin/cloudflared

echo "[5/7] Installing ai-model CLI, password-protected Web UI + OpenAI Gateway, and tty1 status screen..."
mkdir -p /opt/ai-server/models /etc/ai-server

cat > /usr/local/bin/ai-model <<'PYEOF'
#!/usr/bin/env python3
import argparse, json, os, re, sys, urllib.parse, urllib.request
from pathlib import Path

MODELS_DIR = Path(os.environ.get("MODELS_DIR", "/opt/ai-server/models"))
SHORTCUTS = {
    "qwen-7b": "Qwen/Qwen2.5-7B-Instruct-GGUF",
    "gemma-7b": "bartowski/gemma-1.1-7b-it-GGUF",
    "llama-3.2-3b": "bartowski/Llama-3.2-3B-Instruct-GGUF",
}
QUANT_ORDER = ["Q4_K_M", "Q4_K_S", "Q4_0", "Q5_K_M", "Q3_K_M", "Q2_K", "Q8_0"]

def slugify(repo):
    name = re.sub(r"-gguf$", "", repo.split("/")[-1], flags=re.I)
    return re.sub(r"[^a-zA-Z0-9._-]+", "-", name).strip("-").lower() or "model"

def select_gguf(files, quant="Q4_K_M"):
    ggufs = [p for p in files if p.lower().endswith(".gguf")]
    if not ggufs:
        return []
    for q in [quant] + [x for x in QUANT_ORDER if x.upper() != quant.upper()]:
        matches = [p for p in ggufs if q.lower() in Path(p).name.lower()]
        if not matches:
            continue
        splits = sorted([p for p in matches if re.search(r"-\d{5}-of-\d{5}\.gguf$", p, re.I)])
        if splits:
            prefix = re.sub(r"-\d{5}-of-\d{5}\.gguf$", "", splits[0], flags=re.I)
            return [p for p in splits if p.startswith(prefix)]
        return [sorted(matches, key=len)[0]]
    return [sorted(ggufs)[0]]

def load_manifest(mdir=MODELS_DIR):
    p = mdir / "manifest.json"
    return json.loads(p.read_text()) if p.is_file() else {"models": {}}

def save_manifest(data, mdir=MODELS_DIR):
    mdir.mkdir(parents=True, exist_ok=True)
    (mdir / "manifest.json").write_text(json.dumps(data, indent=2))

def pull_model(repo_or_alias, quant="Q4_K_M", hf_token="", mdir=MODELS_DIR, progress_cb=None):
    repo = SHORTCUTS.get(repo_or_alias.lower().strip(), repo_or_alias.strip())
    headers = {"User-Agent": "chromebook-ai-os/2.0"}
    if hf_token:
        headers["Authorization"] = f"Bearer {hf_token}"
    url = f"https://huggingface.co/api/models/{urllib.parse.quote(repo, safe='/')}/tree/main?recursive=1"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as r:
        files = [x["path"] for x in json.loads(r.read()) if x.get("type") == "file"]
    selected = select_gguf(files, quant)
    if not selected:
        raise RuntimeError(f"No .gguf files found in {repo}")
    mdir.mkdir(parents=True, exist_ok=True)
    saved = []
    for rel in selected:
        fname = Path(rel).name
        dest = mdir / fname
        tmp = dest.with_suffix(dest.suffix + ".part")
        dl = f"https://huggingface.co/{urllib.parse.quote(repo, safe='/')}/resolve/main/{urllib.parse.quote(rel, safe='/')}"
        with urllib.request.urlopen(urllib.request.Request(dl, headers=headers), timeout=60) as r:
            total = int(r.headers.get("Content-Length", "0"))
            done = 0
            with open(tmp, "wb") as f:
                while True:
                    chunk = r.read(1024 * 1024)
                    if not chunk:
                        break
                    f.write(chunk)
                    done += len(chunk)
                    if progress_cb:
                        progress_cb(fname, done, total)
        tmp.replace(dest)
        saved.append(fname)
    mid = slugify(repo)
    m = load_manifest(mdir)
    m.setdefault("models", {})[mid] = {
        "file": saved[0], "files": saved, "repo": repo, "quant": quant,
        "display_name": f"{repo.split('/')[-1]} ({quant})", "owned_by": repo.split("/")[0].lower()
    }
    save_manifest(m, mdir)
    return mid, saved

def remove_model(mid, mdir=MODELS_DIR):
    m = load_manifest(mdir)
    entry = m.get("models", {}).pop(mid, None)
    if not entry:
        return False
    for fn in entry.get("files", [entry.get("file")]):
        p = mdir / fn
        if p.exists():
            p.unlink()
    save_manifest(m, mdir)
    return True

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    pp = sp.add_parser("pull"); pp.add_argument("repo"); pp.add_argument("--quant", default="Q4_K_M"); pp.add_argument("--token", default=os.environ.get("HF_TOKEN", ""))
    pl = sp.add_parser("list"); pl.add_argument("--short", action="store_true")
    pr = sp.add_parser("rm"); pr.add_argument("model_id")
    args = ap.parse_args()
    if args.cmd == "list":
        ms = load_manifest().get("models", {})
        if args.short:
            print(", ".join(ms.keys()) if ms else "Downloading...")
        else:
            for k, v in ms.items():
                print(f"- {k:28s} ({v.get('repo')} | {v.get('file')})")
    elif args.cmd == "pull":
        def cb(fn, d, t):
            if t: print(f"\r{fn}: {d/1e6:.1f}/{t/1e6:.1f} MB ({d/t*100:.1f}%)", end="", flush=True)
        mid, fns = pull_model(args.repo, args.quant, args.token, progress_cb=cb)
        print(f"\nInstalled '{mid}' ({', '.join(fns)})")
    elif args.cmd == "rm":
        print("Removed" if remove_model(args.model_id) else "Not found")
PYEOF
chmod 0755 /usr/local/bin/ai-model

cat > /opt/ai-server/ai_gateway.py <<'PYEOF'
#!/usr/bin/env python3
import base64, hmac, http.client, importlib.machinery, importlib.util, json, logging, os, signal, subprocess, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

logging.basicConfig(level=logging.INFO, format="%(asctime)s [%(levelname)s] %(message)s")

def load_ai_model():
    loader = importlib.machinery.SourceFileLoader("ai_model_cli", "/usr/local/bin/ai-model")
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod

HTML = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Chromebook AI Server OS</title>
<style>
body{margin:0;font-family:system-ui,sans-serif;background:#0f172a;color:#f8fafc}
header{padding:16px 24px;border-bottom:1px solid #334155;display:flex;justify-content:space-between;align-items:center}
main{max-width:900px;margin:20px auto;padding:0 16px;display:grid;gap:18px}
.card{background:#1e293b;border:1px solid #334155;border-radius:12px;padding:18px}
.row{display:flex;gap:10px;flex-wrap:wrap}
input,select,button{background:#0f172a;color:#f8fafc;border:1px solid #475569;border-radius:8px;padding:9px 12px;font:inherit}
button{background:#38bdf8;color:#0f172a;font-weight:600;border:none;cursor:pointer}
button.danger{background:#ef4444;color:#fff;padding:5px 10px}
#log{height:280px;overflow-y:auto;background:#0b1220;border-radius:8px;padding:12px;margin:10px 0;display:flex;flex-direction:column;gap:8px}
.m{padding:9px 12px;border-radius:8px;max-width:85%;white-space:pre-wrap}.u{align-self:flex-end;background:#0284c7}.a{align-self:flex-start;background:#1e293b;border:1px solid #334155}
.item{display:flex;justify-content:space-between;align-items:center;padding:8px 0;border-bottom:1px solid #334155}
</style></head><body>
<header><strong>Chromebook AI Server OS</strong><span id="st">Ready</span></header>
<main>
<div class="card"><h3>Download Model from Hugging Face</h3>
<div class="row"><input id="repo" style="flex:2" placeholder="Qwen/Qwen2.5-7B-Instruct-GGUF"><select id="q"><option>Q4_K_M</option><option>Q3_K_M</option><option>Q2_K</option></select><button onclick="pull()">Download</button></div>
<div id="jobs" style="margin-top:8px;color:#94a3b8;font-size:.9rem"></div><div id="mlist" style="margin-top:10px"></div></div>
<div class="card"><h3>Chat</h3>
<div class="row"><select id="msel" style="flex:1"></select><button onclick="refresh()">Refresh</button></div>
<div id="log"></div>
<div class="row"><input id="msg" style="flex:1" placeholder="Type a prompt..." onkeydown="if(event.key==='Enter')send()"><button onclick="send()">Send</button></div></div>
</main><script>
const hist=[];
async function refresh(){
  const [h,m,j]=await Promise.all([fetch('/health').then(r=>r.json()),fetch('/v1/models').then(r=>r.json()),fetch('/api/models/jobs').then(r=>r.json())]);
  document.getElementById('st').textContent=h.active_model?('Active: '+h.active_model):'Idle';
  const ms=m.data||[], sel=document.getElementById('msel'), prev=sel.value;
  sel.innerHTML=ms.map(x=>`<option value="${x.id}">${x.id}</option>`).join('');
  if(prev&&ms.some(x=>x.id===prev)) sel.value=prev;
  document.getElementById('mlist').innerHTML=ms.map(x=>`<div class="item"><span>${x.id}</span><button class="danger" onclick="del('${x.id}')">Remove</button></div>`).join('')||'No models yet.';
  document.getElementById('jobs').innerHTML=Object.values(j).map(x=>`• ${x.repo}: ${x.status} ${x.progress||''} ${x.error||''}`).join('<br>');
}
async function pull(){const repo=document.getElementById('repo').value.trim(),quant=document.getElementById('q').value;if(!repo)return;await fetch('/api/models/pull',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({repo,quant})});document.getElementById('repo').value='';refresh();}
async function del(id){if(!confirm('Delete '+id+'?'))return;await fetch('/api/models/'+encodeURIComponent(id),{method:'DELETE'});refresh();}
function add(c,t){const d=document.createElement('div');d.className='m '+c;d.textContent=t;const l=document.getElementById('log');l.appendChild(d);l.scrollTop=l.scrollHeight;return d;}
async function send(){const i=document.getElementById('msg'),t=i.value.trim(),model=document.getElementById('msel').value;if(!t||!model)return;i.value='';hist.push({role:'user',content:t});add('u',t);const b=add('a','Thinking...');const r=await fetch('/v1/chat/completions',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({model,messages:hist,max_tokens:512})}).then(x=>x.json());const out=r.choices?.[0]?.message?.content||r.error?.message||JSON.stringify(r);b.textContent=out;hist.push({role:'assistant',content:out});refresh();}
refresh();setInterval(refresh,5000);
</script></body></html>"""

class Manager:
    def __init__(self, mdir, port, threads, ctx):
        self.mdir, self.port, self.threads, self.ctx = Path(mdir), port, threads, ctx
        self.lock, self.proc, self.active, self.jobs = threading.Lock(), None, None, {}
    def catalog(self):
        p = self.mdir / "manifest.json"
        return json.loads(p.read_text()).get("models", {}) if p.is_file() else {}
    def list_models(self):
        return [{"id": k, "object": "model", "owned_by": v.get("owned_by","local"), "active": self.active == k} for k, v in self.catalog().items()]
    def stop_locked(self):
        if self.proc:
            self.proc.terminate()
            try: self.proc.wait(timeout=10)
            except Exception: self.proc.kill()
            self.proc = self.active = None
    def ensure(self, mid):
        cat = self.catalog()
        if mid not in cat: raise KeyError(f"Unknown model: {mid}")
        path = self.mdir / cat[mid]["file"]
        with self.lock:
            if self.active == mid and self.proc and self.proc.poll() is None: return
            self.stop_locked()
            self.proc = subprocess.Popen(["/usr/local/bin/llama-server","--host","127.0.0.1","--port",str(self.port),"--model",str(path),"--alias",mid,"--threads",str(self.threads),"--ctx-size",str(self.ctx),"--parallel","1"])
            self.active = mid
            deadline = time.monotonic() + 120
            while time.monotonic() < deadline:
                if self.proc.poll() is not None: raise RuntimeError("llama-server exited")
                try:
                    with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/health", timeout=2) as r:
                        if r.status == 200: return
                except Exception: pass
                time.sleep(0.5)
            raise TimeoutError("llama-server timeout")
    def pull_bg(self, repo, quant, token):
        jid = f"{repo}:{quant}"
        self.jobs[jid] = {"repo": repo, "status": "downloading", "progress": "0%", "error": ""}
        def run():
            try:
                m = load_ai_model()
                mid, _ = m.pull_model(repo, quant, token, self.mdir, lambda fn, d, t: self.jobs[jid].update(progress=f"{d/t*100:.1f}%" if t else ""))
                self.jobs[jid].update(status=f"ready ({mid})", progress="100%")
            except Exception as e:
                self.jobs[jid].update(status="failed", error=str(e))
        threading.Thread(target=run, daemon=True).start()
        return jid
    def delete(self, mid):
        with self.lock:
            if self.active == mid: self.stop_locked()
        return load_ai_model().remove_model(mid, self.mdir)

def authed(hdr, pwd):
    if not pwd: return True
    if hdr.startswith("Bearer "): return hmac.compare_digest(hdr[7:].strip(), pwd)
    if hdr.startswith("Basic "):
        try:
            _, p = base64.b64decode(hdr[6:].strip()).decode().split(":", 1)
            return hmac.compare_digest(p, pwd)
        except Exception: return False
    return False

def main():
    pwd = os.environ.get("SERVER_PASSWORD", "")
    tok = os.environ.get("HF_TOKEN", "")
    mgr = Manager(os.environ.get("MODELS_DIR", "/opt/ai-server/models"), int(os.environ.get("LLAMA_PORT", "8081")), int(os.environ.get("LLAMA_THREADS", "4")), int(os.environ.get("LLAMA_CTX_SIZE", "4096")))
    ilock = threading.Lock()
    class H(BaseHTTPRequestHandler):
        def _json(self, code, obj):
            b = json.dumps(obj).encode()
            self.send_response(code); self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
        def _unauth(self):
            self.send_response(401); self.send_header("WWW-Authenticate",'Basic realm="Chromebook AI Server"'); self.send_header("Content-Length","0"); self.end_headers()
        def do_GET(self):
            if self.path == "/health": return self._json(200, {"status":"ok","active_model":mgr.active})
            if not authed(self.headers.get("Authorization",""), pwd): return self._unauth()
            if self.path in ("/", "/index.html"):
                b = HTML.encode(); self.send_response(200); self.send_header("Content-Type","text/html; charset=utf-8"); self.send_header("Content-Length",str(len(b))); self.end_headers(); self.wfile.write(b)
            elif self.path == "/v1/models": self._json(200, {"object":"list","data":mgr.list_models()})
            elif self.path == "/api/models/jobs": self._json(200, mgr.jobs)
            else: self._json(404, {"error":"not found"})
        def do_DELETE(self):
            if not authed(self.headers.get("Authorization",""), pwd): return self._unauth()
            if self.path.startswith("/api/models/"): return self._json(200, {"deleted": mgr.delete(self.path[12:])})
            self._json(404, {"error":"not found"})
        def do_POST(self):
            if not authed(self.headers.get("Authorization",""), pwd): return self._unauth()
            raw = self.rfile.read(int(self.headers.get("Content-Length","0")))
            body = json.loads(raw)
            if self.path == "/api/models/pull":
                return self._json(202, {"job_id": mgr.pull_bg(body["repo"], body.get("quant","Q4_K_M"), tok)})
            with ilock:
                try: mgr.ensure(body.get("model") or next(iter(mgr.catalog().keys())))
                except Exception as e: return self._json(400, {"error":{"message":str(e)}})
                c = http.client.HTTPConnection("127.0.0.1", mgr.port, timeout=300)
                try:
                    c.request("POST", self.path, body=raw, headers={"Content-Type":"application/json"})
                    r = c.getresponse(); d = r.read()
                    self.send_response(r.status); self.send_header("Content-Type","application/json"); self.send_header("Content-Length",str(len(d))); self.end_headers(); self.wfile.write(d)
                finally: c.close()
    srv = ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("GATEWAY_PORT","8080"))), H)
    signal.signal(signal.SIGTERM, lambda *_: (mgr.stop_locked(), threading.Thread(target=srv.shutdown, daemon=True).start()))
    srv.serve_forever()

if __name__ == "__main__":
    main()
PYEOF
chmod 0755 /opt/ai-server/ai_gateway.py

cat > /usr/local/sbin/status-screen.sh <<'EOF'
#!/usr/bin/env bash
set -u
while true; do
  clear
  LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
  TUNNEL_URL="$(journalctl -u cloudflared-tunnel -n 100 --no-pager 2>/dev/null \
    | grep -oE 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' | tail -n 1 || true)"
  if [[ -z "${TUNNEL_URL}" ]]; then
    if grep -q '^CLOUDFLARE_TUNNEL_TOKEN=.\+' /etc/ai-server/runtime.env 2>/dev/null; then
      TUNNEL_URL="(Using your custom Cloudflare Zero Trust domain)"
    else
      TUNNEL_URL="(Starting Cloudflare Tunnel... wait a few seconds)"
    fi
  fi
  RAM_INFO="$(free -h | awk '/^Mem:/ {printf "%s / %s used", $3, $2}')"
  MODELS_LIST="$(/usr/local/bin/ai-model list --short 2>/dev/null || echo 'Downloading...')"
  cat <<SCREEN
========================================================================
   Chromebook AI Server OS (x86_64) — LIVE STATUS
========================================================================

  Public HTTPS URL:   ${TUNNEL_URL}
  Local LAN IP:       ${LOCAL_IP:-Connecting...}
  Authentication:     Password-protected (Web UI + OpenAI API)

  Memory Usage:       ${RAM_INFO}
  Loaded Models:      ${MODELS_LIST}

  Quick Tips:
   • Open Public HTTPS URL in any browser to Chat or Pull HF models
   • CLI: ai-model pull Qwen/Qwen2.5-7B-Instruct-GGUF
   • Lid can be closed safely — server stays awake!

========================================================================
  Refreshing every 5s... (Press Ctrl+Alt+F2 for shell)
SCREEN
  sleep 5
done
EOF
chmod 0755 /usr/local/sbin/status-screen.sh

cat > /etc/ai-server/runtime.env <<EOF
SERVER_PASSWORD=${SERVER_PASSWORD}
GATEWAY_PORT=8080
LLAMA_PORT=8081
LLAMA_THREADS=4
LLAMA_CTX_SIZE=4096
MODELS_DIR=/opt/ai-server/models
CLOUDFLARE_TUNNEL_TOKEN=${CF_TOKEN}
EOF
chmod 0600 /etc/ai-server/runtime.env

cat > /etc/systemd/system/ai-gateway.service <<'EOF'
[Unit]
Description=Chromebook AI Server OS Gateway
After=network-online.target
[Service]
EnvironmentFile=/etc/ai-server/runtime.env
ExecStart=/usr/bin/python3 /opt/ai-server/ai_gateway.py
Restart=always
[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/cloudflared-tunnel.service <<'EOF'
[Unit]
Description=Cloudflare Tunnel for Chromebook AI Server OS
After=network-online.target ai-gateway.service
[Service]
EnvironmentFile=/etc/ai-server/runtime.env
ExecStart=/bin/bash -c 'if [ -n "${CLOUDFLARE_TUNNEL_TOKEN}" ]; then exec /usr/local/bin/cloudflared tunnel --no-autoupdate run --token "${CLOUDFLARE_TUNNEL_TOKEN}"; else exec /usr/local/bin/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:${GATEWAY_PORT}; fi'
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/chromebook-status.service <<'EOF'
[Unit]
Description=Chromebook AI Server OS Live Status Screen (tty1)
After=network-online.target ai-gateway.service cloudflared-tunnel.service
Conflicts=getty@tty1.service
[Service]
Type=simple
StandardInput=tty
StandardOutput=tty
StandardError=tty
TTYPath=/dev/tty1
ExecStart=/usr/local/sbin/status-screen.sh
Restart=always
[Install]
WantedBy=multi-user.target
EOF

echo "[6/7] Switching to headless AI Server OS mode & enabling firewall..."
systemctl set-default multi-user.target
systemctl disable getty@tty1 || true
ufw default deny incoming || true
ufw default allow outgoing || true
ufw allow ssh || true
ufw --force enable || true

systemctl daemon-reload
systemctl enable --now ssh aSystemic cloudflared-tunnel
systemctl enable chromebook-status

echo "[7/7] Preloading your Hugging Face models..."
IFS=',' read -ra REPOS <<< "${PRELOAD_MODELS}"
for repo in "${REPOS[@]}"; do
  repo="$(echo "${repo}" | xargs)"
  [[ -n "${repo}" ]] && /usr/local/bin/ai-model pull "${repo}" --quant "${MODEL_QUANT}" || true
done

echo ""
echo "========================================================================"
echo "DONE! Rebooting into Chromebook AI Server OS in 5 seconds..."
echo "========================================================================"
sleep 5
reboot
