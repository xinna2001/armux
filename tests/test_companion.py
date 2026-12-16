"""End-to-end integration tests for Pocket Mac HUD Companion Server (v0.2.0)."""

from __future__ import annotations

import json
import math
import struct
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import wave
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT))

from companion.server import AgentController, CompanionHTTPServer  # noqa: E402


def _make_sine_wav_bytes(duration_sec: float = 0.4, rate: int = 16000) -> bytes:
    n_samples = int(duration_sec * rate)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
        tmp_path = Path(tf.name)
    try:
        with wave.open(str(tmp_path), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(rate)
            frames = bytearray()
            for i in range(n_samples):
                sample = int(12000 * math.sin(2 * math.pi * 440 * i / rate))
                frames.extend(struct.pack("<h", sample))
            wf.writeframes(bytes(frames))
        return tmp_path.read_bytes()
    finally:
        tmp_path.unlink(missing_ok=True)


class CompanionIntegrationTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.heartbeat_file = Path(self.tmpdir.name) / "heartbeat.log"
        self.token = "test-secret-token-123"

        # Real Python worker script that appends a timestamp every 40ms
        self.worker_script = Path(self.tmpdir.name) / "fake_agent.py"
        self.worker_script.write_text(
            "import sys, time\n"
            f"hb = {str(self.heartbeat_file)!r}\n"
            "print('AGENT_STARTED:' + ' '.join(sys.argv[1:]), flush=True)\n"
            "i = 0\n"
            "while i < 200:\n"
            "    with open(hb, 'a', encoding='utf-8') as f:\n"
            "        f.write(f'{i}\\n')\n"
            "    i += 1\n"
            "    time.sleep(0.04)\n",
            encoding="utf-8",
        )

        custom_cmd = f"{sys.executable} {self.worker_script} --task {{text}} --wav {{wav}}"
        self.ctrl = AgentController(
            backend="custom",
            custom_cmd=custom_cmd,
            target_names=(),  # Only manage spawned child PGID during test
        )
        self.httpd = CompanionHTTPServer(("127.0.0.1", 0), self.ctrl, self.token)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.ctrl.abort()
        self.httpd.shutdown()
        self.httpd.server_close()
        self.tmpdir.cleanup()

    def _req(
        self,
        method: str,
        path: str,
        body: bytes | dict | None = None,
        token: str | None = "DEFAULT",
        content_type: str = "application/json",
    ) -> tuple[int, dict | str]:
        url = f"http://127.0.0.1:{self.port}{path}"
        hdrs = {}
        if token == "DEFAULT":
            hdrs["Authorization"] = f"Bearer {self.token}"
        elif token:
            hdrs["Authorization"] = f"Bearer {token}"

        raw_body = None
        if isinstance(body, dict):
            raw_body = json.dumps(body).encode("utf-8")
            hdrs["Content-Type"] = "application/json"
        elif isinstance(body, bytes):
            raw_body = body
            hdrs["Content-Type"] = content_type

        req = urllib.request.Request(url, data=raw_body, headers=hdrs, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                raw = resp.read().decode("utf-8")
                if "application/json" in resp.headers.get("Content-Type", ""):
                    return resp.status, json.loads(raw)
                return resp.status, raw
        except urllib.error.HTTPError as err:
            raw = err.read().decode("utf-8")
            return err.code, json.loads(raw)

    def _heartbeat_count(self) -> int:
        if not self.heartbeat_file.exists():
            return 0
        return len(self.heartbeat_file.read_text(encoding="utf-8").splitlines())

    def test_auth_and_blackout_ui(self) -> None:
        # UI HTML loads cleanly
        code, html = self._req("GET", "/", token=None)
        self.assertEqual(code, 200)
        self.assertIn("紧 急 急 停", str(html))

        # API rejects missing/wrong token
        code_unauth, _ = self._req("GET", "/api/status", token="wrong-token")
        self.assertEqual(code_unauth, 401)

        # API accepts valid token
        code_ok, status = self._req("GET", "/api/status")
        self.assertEqual(code_ok, 200)
        assert isinstance(status, dict)
        self.assertEqual(status["state"], "idle")

    def test_real_sigstop_freeze_resume_and_abort(self) -> None:
        # 1. Dispatch command -> starts worker process writing heartbeats every 40ms
        code, res = self._req("POST", "/api/command", {"text": "open feishu"})
        self.assertEqual(code, 200)
        assert isinstance(res, dict)
        self.assertEqual(res["state"], "running")

        # Wait until worker is actively ticking
        deadline = time.time() + 2.0
        while self._heartbeat_count() < 3 and time.time() < deadline:
            time.sleep(0.03)
        self.assertGreaterEqual(self._heartbeat_count(), 3)

        # 2. Engage SIGSTOP freeze -> verify process completely stops ticking!
        code_f, freeze_res = self._req("POST", "/api/freeze", {})
        self.assertEqual(code_f, 200)
        assert isinstance(freeze_res, dict)
        self.assertEqual(freeze_res["state"], "frozen")
        self.assertGreaterEqual(len(freeze_res["frozen_pids"]), 1)

        time.sleep(0.05)
        count_frozen_start = self._heartbeat_count()
        time.sleep(0.25)  # Would advance ~6 ticks if not genuinely SIGSTOP'd!
        count_frozen_end = self._heartbeat_count()
        self.assertEqual(
            count_frozen_start,
            count_frozen_end,
            "Frozen worker MUST NOT advance a single tick while SIGSTOP is active!",
        )

        # 3. Engage SIGCONT resume -> verify process immediately resumes ticking!
        code_r, resume_res = self._req("POST", "/api/resume", {})
        self.assertEqual(code_r, 200)
        assert isinstance(resume_res, dict)
        self.assertEqual(resume_res["state"], "running")

        time.sleep(0.20)
        self.assertGreater(
            self._heartbeat_count(),
            count_frozen_end,
            "Resumed worker MUST advance ticks after SIGCONT!",
        )

        # 4. Hard abort -> terminates process cleanly
        code_a, abort_res = self._req("POST", "/api/abort", {})
        self.assertEqual(code_a, 200)
        assert isinstance(abort_res, dict)
        self.assertEqual(abort_res["state"], "idle")

    def test_wav_upload_validation_and_dispatch(self) -> None:
        # Reject corrupt non-WAV bytes
        code_bad, _ = self._req("POST", "/api/voice-wav", b"not-a-wav-file", content_type="audio/wav")
        self.assertEqual(code_bad, 400)

        # Accept valid 16kHz 16-bit mono PCM WAV
        wav_bytes = _make_sine_wav_bytes(duration_sec=0.35, rate=16000)
        code_ok, res = self._req("POST", "/api/voice-wav", wav_bytes, content_type="audio/wav")
        self.assertEqual(code_ok, 200)
        assert isinstance(res, dict)
        self.assertEqual(res["wav_meta"]["framerate"], 16000)
        self.assertEqual(res["wav_meta"]["channels"], 1)
        self.assertAlmostEqual(res["wav_meta"]["duration_sec"], 0.35, places=1)


if __name__ == "__main__":
    unittest.main()
