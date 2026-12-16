#!/usr/bin/env python3
"""
Pocket Mac HUD Companion Server (v0.2.0)

Zero-dependency macOS/POSIX companion daemon that pairs with free open-source
desktop streamers (Moonlight + Sunshine, RustDesk, VNC) to provide:
  1. Direct mobile-to-Mac voice command & 16-bit WAV dispatch (for OpenSkydive / ChatGPT Skydive)
  2. Kernel-level millisecond SIGSTOP / SIGCONT / SIGTERM hardware kill-switch
  3. Pure-black OLED pocket controller Web UI with AirPods audio-chime + haptic feedback
"""

from __future__ import annotations

import argparse
import hmac
import http.server
import json
import os
import secrets
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import wave
from collections import deque
from pathlib import Path
from typing import Any

DEFAULT_PORT = 8787
DEFAULT_TARGET_NAMES = ("OpenSkydive", "openskydive", "open-skydive", "dexter-server")
STATIC_DIR = Path(__file__).resolve().parent / "static"
STATE_DIR = Path.home() / ".pocket-mac-hud"


def _load_or_create_token(explicit_token: str | None) -> str:
    if explicit_token:
        return explicit_token
    env_tok = os.environ.get("POCKET_HUD_TOKEN", "").strip()
    if env_tok:
        return env_tok
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    tok_file = STATE_DIR / "token"
    if tok_file.exists():
        existing = tok_file.read_text(encoding="utf-8").strip()
        if existing:
            return existing
    tok = secrets.token_urlsafe(18)
    tok_file.write_text(tok + "\n", encoding="utf-8")
    os.chmod(tok_file, 0o600)
    return tok


def _detect_tailscale_ip() -> str | None:
    ts_bin = shutil.which("tailscale")
    if not ts_bin and sys.platform == "darwin":
        app_bin = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        if os.path.exists(app_bin):
            ts_bin = app_bin
    if ts_bin:
        try:
            res = subprocess.run(
                [ts_bin, "ip", "-4"],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            if res.returncode == 0 and res.stdout.strip():
                return res.stdout.strip().splitlines()[0].strip()
        except Exception:
            pass
    return None


def _detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"


def validate_wav_bytes(data: bytes) -> dict[str, int | float]:
    """Verify RIFF WAVE header and return basic audio metadata."""
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        raise ValueError("Invalid WAV header (expected RIFF/WAVE)")
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
        tf.write(data)
        tmp_name = tf.name
    try:
        with wave.open(tmp_name, "rb") as wf:
            channels = wf.getnchannels()
            sampwidth = wf.getsampwidth()
            framerate = wf.getframerate()
            nframes = wf.getnframes()
            duration = nframes / float(framerate) if framerate else 0.0
            return {
                "channels": channels,
                "sampwidth": sampwidth,
                "framerate": framerate,
                "frames": nframes,
                "duration_sec": round(duration, 2),
            }
    finally:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass


class AgentController:
    """Manages Skydive / OpenSkydive execution and kernel-level SIGSTOP freeze."""

    def __init__(
        self,
        backend: str = "auto",
        custom_cmd: str | None = None,
        target_names: tuple[str, ...] = DEFAULT_TARGET_NAMES,
        openskydive_bin: str | None = None,
    ) -> None:
        self._lock = threading.RLock()
        self.backend = backend
        self.custom_cmd = custom_cmd
        self.target_names = target_names
        self.openskydive_bin = openskydive_bin or shutil.which("openskydive") or "openskydive"

        self._proc: subprocess.Popen[str] | None = None
        self._frozen: bool = False
        self._frozen_external_pids: set[int] = set()
        self._last_task: str = ""
        self._started_at: float = time.time()
        self._logs: deque[str] = deque(maxlen=80)
        self._temp_files: list[str] = []

    def _log(self, msg: str) -> None:
        stamp = time.strftime("%H:%M:%S")
        line = f"[{stamp}] {msg}"
        with self._lock:
            self._logs.append(line)

    def _reap_if_exited(self) -> None:
        if self._proc is not None and self._proc.poll() is not None:
            rc = self._proc.returncode
            self._log(f"Agent process (pid={self._proc.pid}) exited with code {rc}")
            self._proc = None
            if not self._frozen_external_pids:
                self._frozen = False
            self._cleanup_temp_files()

    def _cleanup_temp_files(self) -> None:
        while self._temp_files:
            p = self._temp_files.pop()
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass

    def _find_external_agent_pids(self) -> list[int]:
        if not self.target_names:
            return []
        my_pid = os.getpid()
        found: set[int] = set()
        for name in self.target_names:
            try:
                res = subprocess.run(
                    ["pgrep", "-f", name],
                    capture_output=True,
                    text=True,
                    timeout=1.5,
                    check=False,
                )
                if res.returncode == 0:
                    for line in res.stdout.splitlines():
                        line = line.strip()
                        if line.isdigit():
                            pid = int(line)
                            if pid > 1 and pid != my_pid:
                                found.add(pid)
            except Exception:
                pass
        if self._proc is not None:
            found.discard(self._proc.pid)
        return sorted(found)

    def macos_send_key(self, action: str) -> bool:
        """Send macOS System Events keycode (53=Esc, 61=Right Option)."""
        if sys.platform != "darwin":
            return False
        script = (
            'tell application "System Events" to key code 53\n'
            'delay 0.05\n'
            'tell application "System Events" to key code 53'
            if action == "esc"
            else 'tell application "System Events" to key code 61'
        )
        try:
            subprocess.Popen(
                ["osascript", "-e", script],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            return True
        except Exception:
            return False

    def freeze(self) -> dict[str, Any]:
        """Immediately freeze managed process group + matching external agent PIDs via SIGSTOP."""
        t0 = time.perf_counter()
        frozen_pids: list[int] = []
        with self._lock:
            self._reap_if_exited()
            if self._proc is not None and self._proc.poll() is None:
                try:
                    pgid = os.getpgid(self._proc.pid)
                    os.killpg(pgid, signal.SIGSTOP)
                    frozen_pids.append(self._proc.pid)
                except ProcessLookupError:
                    pass
                except PermissionError as exc:
                    self._log(f"PermissionError freezing pgid: {exc}")

            for pid in self._find_external_agent_pids():
                try:
                    os.kill(pid, signal.SIGSTOP)
                    self._frozen_external_pids.add(pid)
                    frozen_pids.append(pid)
                except (ProcessLookupError, PermissionError):
                    pass

            self._frozen = True
            self.macos_send_key("esc")
            elapsed_ms = round((time.perf_counter() - t0) * 1000, 2)
            self._log(f"🛑 FREEZE engaged in {elapsed_ms}ms (pids={frozen_pids})")
            return {
                "ok": True,
                "state": self.get_state(),
                "frozen_pids": frozen_pids,
                "latency_ms": elapsed_ms,
            }

    def resume(self) -> dict[str, Any]:
        """Unfreeze previously SIGSTOP'd processes via SIGCONT."""
        resumed_pids: list[int] = []
        with self._lock:
            self._reap_if_exited()
            if self._proc is not None and self._proc.poll() is None:
                try:
                    pgid = os.getpgid(self._proc.pid)
                    os.killpg(pgid, signal.SIGCONT)
                    resumed_pids.append(self._proc.pid)
                except (ProcessLookupError, PermissionError):
                    pass

            for pid in list(self._frozen_external_pids):
                try:
                    os.kill(pid, signal.SIGCONT)
                    resumed_pids.append(pid)
                except (ProcessLookupError, PermissionError):
                    pass
            self._frozen_external_pids.clear()
            self._frozen = False
            self._log(f"▶️ RESUME sent (pids={resumed_pids})")
            return {
                "ok": True,
                "state": self.get_state(),
                "resumed_pids": resumed_pids,
            }

    def abort(self) -> dict[str, Any]:
        """Hard-terminate active managed agent task (SIGCONT -> SIGTERM -> SIGKILL)."""
        aborted_pids: list[int] = []
        with self._lock:
            self._reap_if_exited()
            if self._proc is not None and self._proc.poll() is None:
                pid = self._proc.pid
                try:
                    pgid = os.getpgid(pid)
                    os.killpg(pgid, signal.SIGCONT)
                    os.killpg(pgid, signal.SIGTERM)
                    aborted_pids.append(pid)
                except (ProcessLookupError, PermissionError):
                    pass
                try:
                    self._proc.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(pid), signal.SIGKILL)
                    except (ProcessLookupError, PermissionError):
                        pass
                self._proc = None

            # Unfreeze external GUI apps after sending Esc so user's desktop app doesn't stay hung
            for pid in list(self._frozen_external_pids):
                try:
                    os.kill(pid, signal.SIGCONT)
                except (ProcessLookupError, PermissionError):
                    pass
            self._frozen_external_pids.clear()
            self._frozen = False
            self.macos_send_key("esc")
            self._cleanup_temp_files()
            self._log(f"✖ ABORT completed (terminated={aborted_pids})")
            return {
                "ok": True,
                "state": "idle",
                "aborted_pids": aborted_pids,
            }

    def _build_command(self, *, text: str | None = None, wav_path: str | None = None) -> list[str]:
        mode = self.backend
        if mode == "auto":
            mode = "custom" if self.custom_cmd else "openskydive"

        if mode == "custom":
            if not self.custom_cmd:
                raise RuntimeError("custom backend selected without --custom-cmd")
            parts = shlex.split(self.custom_cmd)
            out: list[str] = []
            replaced = False
            for token in parts:
                if "{text}" in token:
                    out.append(token.replace("{text}", text or ""))
                    replaced = True
                elif "{wav}" in token:
                    out.append(token.replace("{wav}", wav_path or ""))
                    replaced = True
                else:
                    out.append(token)
            if not replaced and text:
                out.append(text)
            return out

        if mode == "hotkey-audio":
            if wav_path and sys.platform == "darwin":
                self.macos_send_key("wake")
                return ["afplay", wav_path]
            raise RuntimeError("hotkey-audio backend requires macOS and WAV input")

        # Default: openskydive CLI
        cmd = [self.openskydive_bin, "run", "--live", "--yes-live"]
        if wav_path:
            cmd.extend(["--voice-file", wav_path])
        elif text:
            cmd.extend(["--text", text])
        else:
            raise ValueError("Either text or wav_path is required")
        return cmd

    def _stream_reader(self, proc: subprocess.Popen[str]) -> None:
        assert proc.stdout is not None
        try:
            for raw in proc.stdout:
                line = raw.rstrip("\r\n")
                if line:
                    self._log(line)
        except Exception:
            pass
        finally:
            try:
                proc.stdout.close()
            except Exception:
                pass
            with self._lock:
                self._reap_if_exited()

    def dispatch_text(self, text: str) -> dict[str, Any]:
        clean = text.strip()
        if not clean:
            raise ValueError("Empty command text")
        with self._lock:
            if self._frozen or (self._proc is not None and self._proc.poll() is None):
                self.abort()
            cmd = self._build_command(text=clean)
            self._last_task = clean
            self._spawn(cmd)
            return {
                "ok": True,
                "state": self.get_state(),
                "pid": self._proc.pid if self._proc else None,
                "task": clean,
            }

    def dispatch_wav(self, wav_bytes: bytes) -> dict[str, Any]:
        meta = validate_wav_bytes(wav_bytes)
        fd, wav_path = tempfile.mkstemp(prefix="pocket_hud_", suffix=".wav")
        with os.fdopen(fd, "wb") as f:
            f.write(wav_bytes)

        with self._lock:
            if self._frozen or (self._proc is not None and self._proc.poll() is None):
                self.abort()
            self._temp_files.append(wav_path)
            cmd = self._build_command(wav_path=wav_path)
            self._last_task = f"[语音指令 {meta['duration_sec']}s]"
            self._spawn(cmd)
            return {
                "ok": True,
                "state": self.get_state(),
                "pid": self._proc.pid if self._proc else None,
                "wav_meta": meta,
            }

    def _spawn(self, cmd: list[str]) -> None:
        self._log(f"🚀 Launching: {' '.join(shlex.quote(c) for c in cmd)}")
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                bufsize=1,
                start_new_session=True,  # Dedicated PGID for atomic os.killpg(SIGSTOP)
            )
        except FileNotFoundError as exc:
            self._log(f"Executable not found: {cmd[0]} ({exc})")
            raise RuntimeError(
                f"找不到可执行命令 '{cmd[0]}'，请先安装 OpenSkydive 或通过 --custom-cmd 指定 Agent 命令。"
            ) from exc
        self._proc = proc
        self._frozen = False
        t = threading.Thread(target=self._stream_reader, args=(proc,), daemon=True)
        t.start()

    def get_state(self) -> str:
        self._reap_if_exited()
        if self._frozen:
            return "frozen"
        if self._proc is not None and self._proc.poll() is None:
            return "running"
        return "idle"

    def status_snapshot(self) -> dict[str, Any]:
        with self._lock:
            state = self.get_state()
            return {
                "ok": True,
                "state": state,
                "pid": self._proc.pid if self._proc else None,
                "frozen_external_pids": sorted(self._frozen_external_pids),
                "last_task": self._last_task,
                "backend": self.backend,
                "uptime_sec": int(time.time() - self._started_at),
                "logs": list(self._logs)[-20:],
            }


class CompanionHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        controller: AgentController,
        auth_token: str,
    ) -> None:
        super().__init__(server_address, CompanionRequestHandler)
        self.controller = controller
        self.auth_token = auth_token


class CompanionRequestHandler(http.server.BaseHTTPRequestHandler):
    server: CompanionHTTPServer  # type: ignore[assignment]

    def log_message(self, fmt: str, *args: Any) -> None:
        # Keep stdout clean; controller logs important state transitions
        return

    def _send_json(self, status: int, payload: dict[str, Any]) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _check_auth(self, parsed: urllib.parse.ParseResult) -> bool:
        expected = self.server.auth_token
        if not expected:
            return True
        auth_hdr = self.headers.get("Authorization", "")
        if auth_hdr.startswith("Bearer "):
            provided = auth_hdr[7:].strip()
            if hmac.compare_digest(provided, expected):
                return True
        qs = urllib.parse.parse_qs(parsed.query)
        q_tok = (qs.get("token") or [""])[0].strip()
        if q_tok and hmac.compare_digest(q_tok, expected):
            return True
        return False

    def _read_body(self, max_bytes: int = 15 * 1024 * 1024) -> bytes:
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length < 0 or length > max_bytes:
            raise ValueError(f"Payload size {length} out of bounds")
        return self.rfile.read(length) if length > 0 else b""

    def do_GET(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if parsed.path in ("/", "/index.html"):
            index_file = STATIC_DIR / "index.html"
            if not index_file.exists():
                self._send_json(500, {"ok": False, "error": "Missing static/index.html"})
                return
            html = index_file.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(html)
            return

        if not self._check_auth(parsed):
            self._send_json(401, {"ok": False, "error": "Unauthorized (invalid or missing token)"})
            return

        if parsed.path == "/api/status":
            self._send_json(200, self.server.controller.status_snapshot())
            return

        self._send_json(404, {"ok": False, "error": "Not found"})

    def do_POST(self) -> None:
        parsed = urllib.parse.urlparse(self.path)
        if not self._check_auth(parsed):
            self._send_json(401, {"ok": False, "error": "Unauthorized (invalid or missing token)"})
            return

        ctrl = self.server.controller
        try:
            if parsed.path == "/api/freeze":
                self._send_json(200, ctrl.freeze())
                return
            if parsed.path == "/api/resume":
                self._send_json(200, ctrl.resume())
                return
            if parsed.path == "/api/abort":
                self._send_json(200, ctrl.abort())
                return
            if parsed.path == "/api/hotkey":
                raw = self._read_body(4096)
                data = json.loads(raw.decode("utf-8") or "{}")
                key = data.get("key", "wake")
                if key not in ("wake", "esc"):
                    self._send_json(400, {"ok": False, "error": "key must be 'wake' or 'esc'"})
                    return
                ok = ctrl.macos_send_key(key)
                self._send_json(200, {"ok": True, "injected": ok, "key": key})
                return
            if parsed.path == "/api/command":
                raw = self._read_body(65536)
                data = json.loads(raw.decode("utf-8") or "{}")
                res = ctrl.dispatch_text(str(data.get("text", "")))
                self._send_json(200, res)
                return
            if parsed.path == "/api/voice-wav":
                wav_bytes = self._read_body(15 * 1024 * 1024)
                res = ctrl.dispatch_wav(wav_bytes)
                self._send_json(200, res)
                return
            self._send_json(404, {"ok": False, "error": "Unknown endpoint"})
        except ValueError as exc:
            self._send_json(400, {"ok": False, "error": str(exc)})
        except RuntimeError as exc:
            self._send_json(500, {"ok": False, "error": str(exc)})
        except Exception as exc:
            self._send_json(500, {"ok": False, "error": f"Internal error: {exc}"})


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Pocket Mac HUD Companion Server (Voice + SIGSTOP Kill-Switch)")
    p.add_argument("--host", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    p.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"Bind port (default: {DEFAULT_PORT})")
    p.add_argument("--token", help="Explicit auth token (default: auto-generated in ~/.pocket-mac-hud/token)")
    p.add_argument(
        "--backend",
        default="auto",
        choices=["auto", "openskydive", "hotkey-audio", "custom"],
        help="Agent execution backend",
    )
    p.add_argument(
        "--custom-cmd",
        help="Custom command template when --backend=custom (supports {text} and {wav} placeholders)",
    )
    p.add_argument(
        "--openskydive-bin",
        help="Path to openskydive binary (default: auto-detect in PATH)",
    )
    p.add_argument(
        "--target-names",
        default=",".join(DEFAULT_TARGET_NAMES),
        help="Comma-separated external process names to SIGSTOP on freeze (empty to disable)",
    )
    return p.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    token = _load_or_create_token(args.token)
    names = tuple(x.strip() for x in args.target_names.split(",") if x.strip())
    ctrl = AgentController(
        backend=args.backend,
        custom_cmd=args.custom_cmd,
        target_names=names,
        openskydive_bin=args.openskydive_bin,
    )
    srv = CompanionHTTPServer((args.host, args.port), ctrl, token)

    ts_ip = _detect_tailscale_ip()
    lan_ip = _detect_lan_ip()
    print("============================================================")
    print("  🕶️  Pocket Mac HUD Companion v0.2.0 已启动")
    print("============================================================")
    print(f"  本机调试地址 : http://127.0.0.1:{args.port}/?token={token}")
    print(f"  局域网地址   : http://{lan_ip}:{args.port}/?token={token}")
    if ts_ip:
        print(f"  Tailscale直连: http://{ts_ip}:{args.port}/?token={token}")
        print(f"  💡 开启手机浏览器原生录音 (HTTPS): 运行 `tailscale serve --bg {args.port}`")
    print("------------------------------------------------------------")
    print("  按 Ctrl+C 停止服务（退出时会自动解冻并清理子进程）")
    print("============================================================")

    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("\n正在安全退出并清理挂起状态...")
    finally:
        ctrl.abort()
        srv.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
