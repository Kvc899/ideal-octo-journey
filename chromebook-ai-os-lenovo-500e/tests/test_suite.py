#!/usr/bin/env python3
"""Unit tests for password protection, Web UI, HF GGUF resolver, and OpenAI proxy."""

import base64
import importlib.machinery
import importlib.util
import json
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "rootfs" / "opt" / "ai-server"))
import ai_gateway  # noqa: E402

loader = importlib.machinery.SourceFileLoader(
    "ai_model_cli", str(ROOT / "rootfs" / "usr" / "local" / "bin" / "ai-model")
)
spec = importlib.util.spec_from_loader(loader.name, loader)
ai_model = importlib.util.module_from_spec(spec)
loader.exec_module(ai_model)


class MockLlamaHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))
        resp = {
            "id": "chatcmpl-1",
            "object": "chat.completion",
            "model": body.get("model"),
            "choices": [
                {
                    "index": 0,
                    "message": {"role": "assistant", "content": f"ok:{body.get('model')}"},
                    "finish_reason": "stop",
                }
            ],
        }
        payload = json.dumps(resp).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


class StubManager(ai_gateway.ModelManager):
    def __init__(self, models_dir: Path, llama_port: int):
        super().__init__(models_dir=models_dir, llama_port=llama_port)
        self.switches = []

    def ensure_model(self, model_id: str) -> str:
        cat = self.get_catalog()
        if model_id not in cat:
            raise KeyError(model_id)
        if self._active_model != model_id:
            self._active_model = model_id
            self.switches.append(model_id)
        return model_id


class TestHFResolver(unittest.TestCase):
    def test_single_file_gguf_selection(self):
        files = [
            "README.md",
            "gemma-1.1-7b-it-Q2_K.gguf",
            "gemma-1.1-7b-it-Q4_K_M.gguf",
            "gemma-1.1-7b-it-Q8_0.gguf",
        ]
        self.assertEqual(
            ai_model.select_gguf_files(files, "Q4_K_M"),
            ["gemma-1.1-7b-it-Q4_K_M.gguf"],
        )

    def test_split_shard_gguf_selection(self):
        files = [
            "qwen2.5-7b-instruct-q4_k_m-00001-of-00002.gguf",
            "qwen2.5-7b-instruct-q4_k_m-00002-of-00002.gguf",
            "qwen2.5-7b-instruct-q8_0-00001-of-00003.gguf",
        ]
        self.assertEqual(
            ai_model.select_gguf_files(files, "Q4_K_M"),
            [
                "qwen2.5-7b-instruct-q4_k_m-00001-of-00002.gguf",
                "qwen2.5-7b-instruct-q4_k_m-00002-of-00002.gguf",
            ],
        )

    def test_slugify_repo(self):
        self.assertEqual(ai_model.slugify_repo("Qwen/Qwen2.5-7B-Instruct-GGUF"), "qwen2.5-7b-instruct")


class TestGatewaySecurityAndProxy(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        models_dir = Path(self.tmpdir.name)
        (models_dir / "qwen.gguf").write_bytes(b"MOCK")
        (models_dir / "gemma.gguf").write_bytes(b"MOCK")
        (models_dir / "manifest.json").write_text(
            json.dumps(
                {
                    "models": {
                        "qwen2.5-7b-instruct": {"file": "qwen.gguf", "display_name": "Qwen 7B"},
                        "gemma-1.1-7b-it": {"file": "gemma.gguf", "display_name": "Gemma 7B"},
                    }
                }
            ),
            encoding="utf-8",
        )

        self.mock_llama = HTTPServer(("127.0.0.1", 0), MockLlamaHandler)
        threading.Thread(target=self.mock_llama.serve_forever, daemon=True).start()

        self.password = "super-secret-pass"
        self.manager = StubManager(models_dir, self.mock_llama.server_port)
        self.gateway = ThreadingHTTPServer(
            ("127.0.0.1", 0),
            ai_gateway.make_handler(self.manager, self.password, "", threading.Lock()),
        )
        threading.Thread(target=self.gateway.serve_forever, daemon=True).start()

    def tearDown(self):
        self.gateway.shutdown()
        self.gateway.server_close()
        self.mock_llama.shutdown()
        self.mock_llama.server_close()
        self.tmpdir.cleanup()

    def _open(self, path, method="GET", body=None, headers=None):
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.gateway.server_port}{path}",
            data=json.dumps(body).encode("utf-8") if body is not None else None,
            headers=headers or {},
            method=method,
        )
        return urllib.request.urlopen(req, timeout=5)

    def test_dashboard_requires_password_and_accepts_basic_auth(self):
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            self._open("/")
        self.assertEqual(ctx.exception.code, 401)
        self.assertIn("Basic", ctx.exception.headers.get("WWW-Authenticate", ""))

        b64 = base64.b64encode(f"admin:{self.password}".encode()).decode()
        with self._open("/", headers={"Authorization": f"Basic {b64}"}) as resp:
            self.assertEqual(resp.status, 200)
            self.assertIn("Chromebook ARM64 AI Server", resp.read().decode("utf-8"))

    def test_openai_endpoint_accepts_bearer_and_swaps_models(self):
        headers = {
            "Authorization": f"Bearer {self.password}",
            "Content-Type": "application/json",
        }
        with self._open(
            "/v1/chat/completions",
            method="POST",
            headers=headers,
            body={"model": "qwen2.5-7b-instruct", "messages": [{"role": "user", "content": "hi"}]},
        ) as r1:
            self.assertEqual(json.loads(r1.read())["choices"][0]["message"]["content"], "ok:qwen2.5-7b-instruct")

        with self._open(
            "/v1/chat/completions",
            method="POST",
            headers=headers,
            body={"model": "gemma-1.1-7b-it", "messages": [{"role": "user", "content": "hi"}]},
        ) as r2:
            self.assertEqual(json.loads(r2.read())["choices"][0]["message"]["content"], "ok:gemma-1.1-7b-it")

        self.assertEqual(self.manager.switches, ["qwen2.5-7b-instruct", "gemma-1.1-7b-it"])


if __name__ == "__main__":
    unittest.main()
