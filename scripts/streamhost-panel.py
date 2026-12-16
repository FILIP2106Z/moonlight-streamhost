#!/usr/bin/env python3
"""Panel WWW trybu Docker dla moonlight-streamhost.

Lekki serwer (tylko biblioteka standardowa Pythona) z jednym plikiem HTML/CSS/JS.
Umożliwia z przeglądarki:
  * dodanie maszyny do Tailscale (link do logowania albo auth key) i pokazanie IP,
  * sparowanie klienta Moonlight 4-cyfrowym PIN-em przez lokalne API Sunshine,
  * instalację Steam i Prism Launcher (z logiem na żywo), które dopisują się
    jako aplikacje w Sunshine.

Endpointy:
  GET  /                     panel (HTML)
  GET  /api/health           healthcheck dla Dockera
  GET  /api/status           stan systemu, Tailscale, Sunshine i aplikacji
  POST /api/tailscale/up     {"hostname": "...", "authkey": "..."} (authkey opcjonalny)
  POST /api/pair             {"pin": "1234", "name": "klient"}
  POST /api/apps/install     {"app": "steam" | "prism"}
"""
from __future__ import annotations

import base64
import glob
import hmac
import json
import os
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

# ---------------------------------------------------------------------------
# Konfiguracja (env pozwala też testować panel bez Dockera)
# ---------------------------------------------------------------------------
STATE_DIR = Path(os.environ.get("STREAMHOST_STATE_DIR", "/var/lib/streamhost"))
RUN_DIR = Path(os.environ.get("STREAMHOST_RUN_DIR", "/run/streamhost"))
LOG_DIR = Path(os.environ.get("STREAMHOST_LOG_DIR", "/var/log"))
APP_LOG_DIR = Path(os.environ.get("STREAMHOST_APP_LOG_DIR", str(LOG_DIR)))
SUNSHINE_HOME = Path(os.environ.get("STREAMHOST_SUNSHINE_HOME", "/home/streamhost"))
SUNSHINE_CONFIG = SUNSHINE_HOME / ".config" / "sunshine" / "sunshine.conf"
SUNSHINE_API = os.environ.get("STREAMHOST_SUNSHINE_API", "https://127.0.0.1:47990").rstrip("/")
SUNSHINE_PORT = int(os.environ.get("STREAMHOST_SUNSHINE_PORT", "47989"))
SUNSHINE_USER = os.environ.get("SUNSHINE_USER", "admin")
PASS_FILE_ENV = os.environ.get("STREAMHOST_SUNSHINE_PASS_FILE", "").strip()

TAILSCALE = os.environ.get("STREAMHOST_TAILSCALE_BIN", "tailscale")
TAILSCALED_LOG = Path(os.environ.get("STREAMHOST_TAILSCALED_LOG", str(LOG_DIR / "tailscaled.log")))
TAILSCALE_UP_LOG = LOG_DIR / "tailscale-up.log"
DEFAULT_TS_HOSTNAME = os.environ.get("TS_HOSTNAME", "gpu-stream") or "gpu-stream"

CONTAINER_LOG = Path(
    os.environ.get("STREAMHOST_CONTAINER_LOG", str(STATE_DIR / "container.log"))
)
TUNNEL_BIN = os.environ.get("STREAMHOST_TUNNEL_BIN", "cloudflared")
TUNNEL_MODE = os.environ.get("STREAMHOST_TUNNEL", "auto").strip().lower()
TUNNEL_LOG = Path(os.environ.get("STREAMHOST_TUNNEL_LOG", str(LOG_DIR / "cloudflared.log")))
TUNNEL_TOKEN_FILE = Path(
    os.environ.get("STREAMHOST_PANEL_TOKEN_FILE", str(STATE_DIR / "panel_token"))
)
TUNNEL_URL_RE = re.compile(r"https://[A-Za-z0-9-]+\.trycloudflare\.com")
try:
    PAIR_TIMEOUT = max(10.0, float(os.environ.get("STREAMHOST_PAIR_TIMEOUT", "60")))
except ValueError:
    PAIR_TIMEOUT = 60.0
PAIRING_ID_RE = re.compile(r"^[0-9a-fA-F]{32}$")
TOKEN_COOKIE = "streamhost_token"

APPS_SCRIPT = os.environ.get("STREAMHOST_APPS_SCRIPT", "/usr/local/bin/streamhost-apps.sh")
STEAM_PATHS = [
    os.environ.get("STREAMHOST_STEAM_BIN", ""),
    "/usr/bin/steam",
    "/usr/games/steam",
    "/usr/local/bin/streamhost-app-steam",
]
PRISM_PATHS = [
    os.environ.get("STREAMHOST_PRISM_BIN", ""),
    "/home/streamhost/apps/prismlauncher/PrismLauncher",
    "/opt/prismlauncher/PrismLauncher",
]
APP_NAMES = {"steam": "Steam", "prism": "Prism Launcher"}

PANEL_PORT = int(os.environ.get("STREAMHOST_PANEL_PORT", "8080"))
PANEL_LISTEN = os.environ.get("STREAMHOST_PANEL_LISTEN", "0.0.0.0")
PANEL_PASSWORD = (
    os.environ.get("STREAMHOST_PANEL_PASSWORD") or os.environ.get("PANEL_PASSWORD") or ""
)
PANEL_USER = os.environ.get("PANEL_USER", "admin")
DISPLAY = os.environ.get("STREAMHOST_DISPLAY", ":99")
TUN_PATH = Path(os.environ.get("STREAMHOST_TUN_PATH", "/dev/net/tun"))

HTML_PATH = Path(
    os.environ.get(
        "STREAMHOST_PANEL_HTML", str(Path(__file__).resolve().parent / "streamhost-panel.html")
    )
)

TS_URL_RE = re.compile(r"https://login\.tailscale\.com/[A-Za-z0-9/_.?=&%-]+")
HOSTNAME_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$")
AUTHKEY_RE = re.compile(r"^tskey-[A-Za-z0-9_-]{8,}$")
PIN_RE = re.compile(r"^\d{4}$")

TS_LOCK = threading.RLock()
TS_JOB = {
    "running": False,
    "auth_url": None,
    "error": None,
    "lines": [],
    "started": 0.0,
    "exit": None,
}

APP_LOCK = threading.RLock()
APP_JOBS: dict[str, dict] = {}

TUNNEL_LOCK = threading.RLock()
TUNNEL_PROC: subprocess.Popen | None = None
TUNNEL_GEN = 0
TUNNEL_JOB = {
    "running": False,
    "url": None,
    "error": None,
    "lines": [],
    "started": 0.0,
    "exit": None,
}
TOKEN_LOCK = threading.Lock()

GPU_CACHE = {"ts": 0.0, "data": None}
GPU_LOCK = threading.Lock()


# ---------------------------------------------------------------------------
# Pomocnicze
# ---------------------------------------------------------------------------
def tail_lines(path: Path, limit: int = 20) -> list[str]:
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    lines = text.splitlines()
    return lines[-limit:]


def append_line(path: Path, line: str) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(line.rstrip("\n") + "\n")
    except OSError:
        pass


def read_log_lines(path: Path, limit: int = 200) -> list[str]:
    try:
        size = path.stat().st_size
        if size > 2_000_000:
            with open(path, "rb") as handle:
                handle.seek(max(0, size - 500_000))
                text = handle.read().decode("utf-8", errors="replace")
        else:
            text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return text.splitlines()[-limit:]


def logs_payload(source: str, limit: int) -> tuple[int, dict]:
    limit = max(10, min(limit, 1000))
    source = source.strip().lower()
    if source in ("docker", "container"):
        path = CONTAINER_LOG
        lines = read_log_lines(path, limit)
        return 200, {
            "ok": True,
            "source": "docker",
            "path": str(path),
            "available": path.is_file(),
            "lines": lines,
            "note": "" if path.is_file() else "Brak mirrora logów kontenera — zrestartuj kontener po aktualizacji obrazu.",
        }
    if source == "sunshine":
        candidates = [
            SUNSHINE_HOME / ".config" / "sunshine" / "sunshine.log",
            LOG_DIR / "sunshine.log",
        ]
        path = next((item for item in candidates if item.is_file()), candidates[0])
        lines = read_log_lines(path, limit)
        return 200, {
            "ok": True,
            "source": source,
            "path": str(path),
            "available": path.is_file(),
            "lines": lines,
            "note": "" if path.is_file() else "Sunshine nie zapisał jeszcze logu.",
        }
    if source == "tailscale":
        chunks: list[str] = []
        paths: list[str] = []
        for label, path in (("tailscale-up", TAILSCALE_UP_LOG), ("tailscaled", TAILSCALED_LOG)):
            if path.is_file():
                paths.append(str(path))
                lines = read_log_lines(path, max(20, limit // 2))
                if lines:
                    chunks.append(f"--- {label}: {path} ---")
                    chunks.extend(lines)
        available = bool(paths)
        return 200, {
            "ok": True,
            "source": source,
            "path": ", ".join(paths),
            "available": available,
            "lines": chunks[-limit:],
            "note": "" if available else "Tailscale nie zapisał jeszcze logów.",
        }
    if source == "tunnel":
        path = TUNNEL_LOG
        lines = read_log_lines(path, limit)
        return 200, {
            "ok": True,
            "source": source,
            "path": str(path),
            "available": path.is_file(),
            "lines": lines,
            "note": "" if path.is_file() else "Tunel nie zapisał jeszcze logu.",
        }
    if source in ("steam", "prism"):
        path = app_log_path(source)
        lines = read_log_lines(path, limit)
        return 200, {
            "ok": True,
            "source": source,
            "path": str(path),
            "available": path.is_file(),
            "lines": lines,
            "note": "" if path.is_file() else "Instalator nie zapisał jeszcze logu.",
        }
    return 400, {
        "ok": False,
        "error": "Nieznane źródło logów (dozwolone: docker, sunshine, tailscale, tunnel, steam, prism).",
    }


def tunnel_enabled() -> bool:
    return TUNNEL_MODE not in ("0", "off", "false", "no", "none", "disabled")


def tunnel_binary_path() -> str | None:
    if executable_exists(TUNNEL_BIN):
        return TUNNEL_BIN
    found = shutil.which(TUNNEL_BIN)
    return found if found and executable_exists(found) else None


def public_token() -> str:
    configured = os.environ.get("STREAMHOST_PANEL_TOKEN", "").strip()
    if configured:
        return configured
    with TOKEN_LOCK:
        try:
            if TUNNEL_TOKEN_FILE.is_file():
                value = TUNNEL_TOKEN_FILE.read_text(encoding="utf-8", errors="replace").strip()
                if value:
                    return value
        except OSError:
            pass
        value = secrets.token_hex(16)
        try:
            TUNNEL_TOKEN_FILE.parent.mkdir(parents=True, exist_ok=True)
            TUNNEL_TOKEN_FILE.write_text(value + "\n", encoding="utf-8")
            os.chmod(TUNNEL_TOKEN_FILE, 0o600)
        except OSError:
            pass
        return value


def tunnel_url_with_token(url: str | None) -> str | None:
    if not url:
        return None
    if not tunnel_enabled():
        return url
    return f"{url.rstrip('/')}/?token={urllib.parse.quote(public_token())}"


def panel_urls() -> list[dict]:
    """Adresy awaryjne panelu (localhost / LAN / własny URL z env)."""
    found: list[dict] = []
    seen: set[str] = set()

    def add(url: str, label: str) -> None:
        url = url.strip().rstrip("/")
        if not url or url in seen:
            return
        seen.add(url)
        found.append({"url": url, "label": label})

    configured = os.environ.get("STREAMHOST_PANEL_PUBLIC_URL", "").strip()
    for item in re.split(r"[,\s]+", configured):
        if item:
            if "://" not in item:
                item = "http://" + item
            add(item, "skonfigurowany adres (STREAMHOST_PANEL_PUBLIC_URL)")
    add(f"http://localhost:{PANEL_PORT}", "ten komputer (host / WSL)")
    try:
        host = socket.gethostname().strip()
        if host:
            add(f"http://{host}:{PANEL_PORT}", f"nazwa hosta ({host})")
    except OSError:
        pass
    if shutil.which("ip"):
        try:
            result = subprocess.run(
                ["ip", "-4", "-o", "addr", "show", "scope", "global"],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            for match in re.finditer(r"\binet (\d+\.\d+\.\d+\.\d+)/", result.stdout):
                add(f"http://{match.group(1)}:{PANEL_PORT}", "adres IP tego hosta / kontenera")
        except (OSError, subprocess.SubprocessError):
            pass
    return found


def tunnel_status() -> dict:
    enabled = tunnel_enabled()
    binary = tunnel_binary_path()
    with TUNNEL_LOCK:
        running = bool(TUNNEL_JOB["running"])
        url = TUNNEL_JOB["url"]
        error = TUNNEL_JOB["error"]
        lines = list(TUNNEL_JOB["lines"][-30:])
    if not enabled:
        hint = "Tunel publiczny wyłączony (STREAMHOST_TUNNEL=0)."
    elif not binary:
        hint = "Brak cloudflared w obrazie — panel działa tylko lokalnie / w sieci LAN."
        if running:
            error = error or hint
    else:
        hint = ""
    return {
        "enabled": enabled,
        "available": bool(binary),
        "running": running,
        "url": url,
        "url_with_token": tunnel_url_with_token(url) if enabled else url,
        "error": error,
        "hint": hint,
        "log_tail": (lines or read_log_lines(TUNNEL_LOG, 20)),
        "urls": panel_urls(),
    }


def _tunnel_worker(gen: int) -> None:
    global TUNNEL_PROC
    binary = tunnel_binary_path()
    if not binary:
        with TUNNEL_LOCK:
            if gen == TUNNEL_GEN:
                TUNNEL_JOB.update(
                    {"running": False, "error": "Nie znaleziono binarki cloudflared.", "exit": 127}
                )
        return
    cmd = [
        binary,
        "tunnel",
        "--no-autoupdate",
        "--url",
        f"http://127.0.0.1:{PANEL_PORT}",
    ]
    try:
        TUNNEL_LOG.parent.mkdir(parents=True, exist_ok=True)
        append_line(TUNNEL_LOG, f"\n--- {time.strftime('%Y-%m-%d %H:%M:%S')} ---")
        with subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            text=True,
            bufsize=1,
            start_new_session=True,
        ) as proc:
            with TUNNEL_LOCK:
                if gen == TUNNEL_GEN:
                    TUNNEL_PROC = proc
            assert proc.stdout is not None
            for raw_line in proc.stdout:
                line = raw_line.rstrip("\n")
                if not line.strip():
                    continue
                append_line(TUNNEL_LOG, line[:600])
                with TUNNEL_LOCK:
                    if gen != TUNNEL_GEN:
                        continue
                    TUNNEL_JOB["lines"].append(line[:600])
                    if len(TUNNEL_JOB["lines"]) > 80:
                        TUNNEL_JOB["lines"] = TUNNEL_JOB["lines"][-80:]
                match = TUNNEL_URL_RE.search(line)
                if match:
                    url = match.group(0)
                    with TUNNEL_LOCK:
                        if gen == TUNNEL_GEN:
                            TUNNEL_JOB["url"] = url
                            TUNNEL_JOB["error"] = None
                    token_url = tunnel_url_with_token(url)
                    print(f"[panel] publiczny URL panelu: {token_url}", flush=True)
            returncode = proc.wait()
        with TUNNEL_LOCK:
            if gen == TUNNEL_GEN:
                TUNNEL_JOB["exit"] = returncode
                TUNNEL_JOB["url"] = None
                if returncode != 0:
                    last = next((x for x in reversed(TUNNEL_JOB["lines"]) if x.strip()), "")
                    detail = f": {last[:200]}" if last else ""
                    TUNNEL_JOB["error"] = f"cloudflared zakończył się kodem {returncode}{detail}"
    except FileNotFoundError:
        with TUNNEL_LOCK:
            if gen == TUNNEL_GEN:
                TUNNEL_JOB["error"] = "Nie znaleziono binarki cloudflared."
    except Exception as exc:  # noqa: BLE001 - panel nie może umrzeć od błędu tunelu
        with TUNNEL_LOCK:
            if gen == TUNNEL_GEN:
                TUNNEL_JOB["error"] = f"Błąd tunelu publicznego: {exc}"
    finally:
        with TUNNEL_LOCK:
            if gen == TUNNEL_GEN:
                TUNNEL_PROC = None
                TUNNEL_JOB["running"] = False


def start_tunnel(force: bool = False) -> dict:
    global TUNNEL_GEN
    if not tunnel_enabled():
        return {"ok": False, "enabled": False, "error": "Tunel publiczny jest wyłączony."}
    if not tunnel_binary_path():
        return {"ok": False, "enabled": True, "error": "Brak cloudflared w obrazie."}
    with TUNNEL_LOCK:
        proc = TUNNEL_PROC
        if TUNNEL_JOB["running"] and not force:
            return {"ok": True, "running": True}
        if proc is not None:
            try:
                proc.terminate()
            except OSError:
                pass
        TUNNEL_GEN += 1
        gen = TUNNEL_GEN
        TUNNEL_JOB.update(
            {
                "running": True,
                "url": None,
                "error": None,
                "lines": [],
                "started": time.time(),
                "exit": None,
            }
        )
    thread = threading.Thread(
        target=_tunnel_worker, args=(gen,), name="public-tunnel", daemon=True
    )
    thread.start()
    return {"ok": True, "started": True}


def clean_client_name(raw: str) -> str:
    value = re.sub(r"[\x00-\x1f\x7f]", "", str(raw or "")).strip() or "klient"
    encoded = value.encode("utf-8")
    if len(encoded) > 128:
        value = encoded[:128].decode("utf-8", errors="ignore").strip() or "klient"
    return value


def executable_exists(path: str) -> bool:
    return bool(path) and os.path.isfile(path) and os.access(path, os.X_OK)


def find_pass_file() -> Path | None:
    if PASS_FILE_ENV:
        candidate = Path(PASS_FILE_ENV)
        return candidate if candidate.is_file() else None
    candidates = [
        SUNSHINE_HOME / ".sunshine_webui_pass",
        Path("/root/.sunshine_webui_pass"),
        Path("/home/streamhost/.sunshine_webui_pass"),
    ]
    seen = set()
    for candidate in candidates:
        key = str(candidate)
        if key in seen:
            continue
        seen.add(key)
        if candidate.is_file():
            return candidate
    return None


def read_sunshine_pass() -> str | None:
    path = find_pass_file()
    if path is None:
        return None
    try:
        value = path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return None
    return value or None


def port_open(port: int) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=0.4):
            return True
    except OSError:
        return False


def x11_ok() -> bool:
    number = DISPLAY.lstrip(":").split(".")[0]
    if not number:
        return False
    return Path(f"/tmp/.X11-unix/X{number}").exists()


def audio_ok() -> bool:
    return (RUN_DIR / "pulse" / "native").exists()


def gpu_info() -> dict:
    now = time.time()
    with GPU_LOCK:
        cached = GPU_CACHE["data"]
        if cached is not None and now - GPU_CACHE["ts"] < 20:
            return dict(cached)

    info = {"ok": False, "name": "brak GPU"}
    nvidia_smi = shutil.which("nvidia-smi")
    if nvidia_smi:
        try:
            proc = subprocess.run(
                [nvidia_smi, "--query-gpu=name", "--format=csv,noheader"],
                capture_output=True,
                text=True,
                timeout=3,
            )
            first = (proc.stdout or "").strip().splitlines()
            if proc.returncode == 0 and first and first[0].strip():
                info = {"ok": True, "name": first[0].strip()}
        except (OSError, subprocess.SubprocessError):
            pass

    if not info["ok"]:
        renders = sorted(glob.glob("/dev/dri/renderD*"))
        if renders:
            info = {"ok": True, "name": f"DRM ({os.path.basename(renders[0])})"}
        elif Path("/dev/dri").exists():
            info = {"ok": True, "name": "DRM"}

    with GPU_LOCK:
        GPU_CACHE["ts"] = now
        GPU_CACHE["data"] = info
    return dict(info)


def app_installed(app: str) -> bool:
    if app == "steam":
        return any(executable_exists(path) for path in STEAM_PATHS if path)
    if app == "prism":
        return any(executable_exists(path) for path in PRISM_PATHS if path)
    return False


def app_log_path(app: str) -> Path:
    return APP_LOG_DIR / f"streamhost-app-{app}.log"


# ---------------------------------------------------------------------------
# Tailscale
# ---------------------------------------------------------------------------
def tailscale_status() -> dict:
    installed = bool(shutil.which(TAILSCALE)) or executable_exists(TAILSCALE)
    tun_ok = TUN_PATH.exists()
    data = None
    output = ""
    error = ""
    if installed:
        try:
            proc = subprocess.run(
                [TAILSCALE, "status", "--json"],
                capture_output=True,
                text=True,
                timeout=4,
            )
            output = (proc.stdout or "").strip()
            if output:
                try:
                    data = json.loads(output)
                except json.JSONDecodeError:
                    error = (proc.stderr or output).strip()[:300]
            else:
                error = (proc.stderr or "").strip()[:300]
        except (OSError, subprocess.SubprocessError) as exc:
            error = str(exc)

    daemon = isinstance(data, dict)
    state = ""
    ip = ""
    hostname = ""
    auth_url = None
    if daemon:
        state = str(data.get("BackendState") or "")
        for candidate in data.get("TailscaleIPs") or []:
            if isinstance(candidate, str) and ":" not in candidate:
                ip = candidate
                break
        self_info = data.get("Self") or {}
        if isinstance(self_info, dict):
            hostname = str(self_info.get("HostName") or "")
            if not hostname:
                dns_name = str(self_info.get("DNSName") or "")
                hostname = dns_name.split(".")[0] if dns_name else ""
        candidate_url = data.get("AuthURL") or data.get("AuthUrl")
        if isinstance(candidate_url, str) and TS_URL_RE.search(candidate_url):
            auth_url = candidate_url

    connected = state == "Running" and bool(ip)
    if not hostname and connected:
        hostname = DEFAULT_TS_HOSTNAME

    hint = ""
    if not installed:
        hint = "Binarka tailscale nie jest dostępna w kontenerze."
    elif not tun_ok:
        hint = (
            "Brak /dev/net/tun w kontenerze — uruchom obraz z "
            "--device /dev/net/tun --cap-add NET_ADMIN. Bez TUN-u Tailscale "
            "nie przeniesie ruchu Moonlight (UDP)."
        )
    elif not daemon:
        hint = (
            "Daemon tailscaled nie odpowiada. Sprawdź log poniżej — typowo brakuje "
            "/dev/net/tun albo uprawnienia NET_ADMIN."
        )

    with TS_LOCK:
        job = {
            "running": TS_JOB["running"],
            "auth_url": TS_JOB["auth_url"],
            "error": TS_JOB["error"],
            "lines": list(TS_JOB["lines"][-20:]),
        }

    # Jeśli zewnętrzny proces logowania podał URL, a status JSON go nie zawiera,
    # pokaż go w panelu.
    if not connected and job["auth_url"] and not job["running"] and not job["error"]:
        job["error"] = None

    tail = tail_lines(TAILSCALED_LOG, 12)
    if not tail and error:
        tail = [error]

    return {
        "installed": installed,
        "daemon": daemon,
        "state": state,
        "connected": connected,
        "ip": ip,
        "hostname": hostname,
        "auth_url": auth_url,
        "job": job,
        "log_tail": tail,
        "hint": hint,
        "tun": tun_ok,
        "default_hostname": DEFAULT_TS_HOSTNAME,
    }


def add_sunshine_origin(ip: str) -> None:
    """Best-effort: dopisz origin Web UI Sunshine dla IP Tailscale."""
    if not ip:
        return
    try:
        if not SUNSHINE_CONFIG.is_file():
            return
        text = SUNSHINE_CONFIG.read_text(encoding="utf-8", errors="replace")
        origin = f"https://{ip}:47990"
        if origin in text:
            return
        with open(SUNSHINE_CONFIG, "a", encoding="utf-8") as handle:
            handle.write(f"csrf_allowed_origins = {origin}\n")
    except OSError:
        pass


def _tailscale_worker(cmd: list[str], authkey: str) -> None:
    try:
        TAILSCALE_UP_LOG.parent.mkdir(parents=True, exist_ok=True)
        append_line(TAILSCALE_UP_LOG, f"\n--- {time.strftime('%Y-%m-%d %H:%M:%S')} ---")
        with subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            stdin=subprocess.DEVNULL,
            text=True,
            bufsize=1,
            start_new_session=True,
        ) as proc:
            assert proc.stdout is not None
            for raw_line in proc.stdout:
                line = raw_line.rstrip("\n")
                if authkey:
                    line = line.replace(authkey, "***")
                if not line.strip():
                    continue
                with TS_LOCK:
                    TS_JOB["lines"].append(line[:500])
                    if len(TS_JOB["lines"]) > 40:
                        TS_JOB["lines"] = TS_JOB["lines"][-40:]
                append_line(TAILSCALE_UP_LOG, line[:500])
                match = TS_URL_RE.search(line)
                if match:
                    with TS_LOCK:
                        TS_JOB["auth_url"] = match.group(0)
            returncode = proc.wait()

        with TS_LOCK:
            TS_JOB["exit"] = returncode
        connected = False
        for _ in range(6):
            status = tailscale_status()
            if status["connected"]:
                connected = True
                add_sunshine_origin(status["ip"])
                break
            if returncode == 0:
                time.sleep(0.4)
                continue
            break
        with TS_LOCK:
            if connected:
                TS_JOB["error"] = None
            elif returncode != 0:
                last = next(
                    (line for line in reversed(TS_JOB["lines"]) if line.strip()), ""
                )
                detail = f": {last[:200]}" if last else ""
                TS_JOB["error"] = f"tailscale up zakończył się kodem {returncode}{detail}"
            else:
                TS_JOB["error"] = "Tailscale nie połączył się — sprawdź log poniżej."
    except FileNotFoundError:
        with TS_LOCK:
            TS_JOB["error"] = "Nie znaleziono binarki tailscale w obrazie."
    except Exception as exc:  # noqa: BLE001 - panel nie może umrzeć od błędu procesu
        with TS_LOCK:
            TS_JOB["error"] = f"Błąd uruchomienia tailscale: {exc}"
    finally:
        with TS_LOCK:
            TS_JOB["running"] = False


def start_tailscale_up(hostname: str, authkey: str = "") -> dict:
    with TS_LOCK:
        if TS_JOB["running"]:
            return {"ok": True, "running": True}
        status = tailscale_status()
        if status["connected"]:
            return {"ok": True, "connected": True}
        if not status["installed"]:
            return {"ok": False, "error": "Tailscale nie jest zainstalowany w obrazie."}
        if not status["daemon"]:
            return {
                "ok": False,
                "error": status["hint"] or "Daemon tailscaled nie działa — sprawdź log.",
            }
        cmd = [TAILSCALE, "up", "--accept-dns=false", "--hostname", hostname]
        if authkey:
            cmd += ["--authkey", authkey]
        TS_JOB.update(
            {
                "running": True,
                "auth_url": None,
                "error": None,
                "lines": [],
                "started": time.time(),
                "exit": None,
            }
        )

    thread = threading.Thread(
        target=_tailscale_worker, args=(cmd, authkey), name="tailscale-up", daemon=True
    )
    thread.start()
    return {"ok": True, "started": True}


# ---------------------------------------------------------------------------
# Aplikacje (Steam / Prism Launcher)
# ---------------------------------------------------------------------------
def start_app_install(app: str) -> tuple[int, dict]:
    if app not in APP_NAMES:
        return 400, {"ok": False, "error": "Nieznana aplikacja."}
    with APP_LOCK:
        if app_installed(app):
            return 200, {"ok": True, "already": True}
        job = APP_JOBS.get(app)
        if job is not None:
            try:
                if job["proc"].poll() is None:
                    return 200, {"ok": True, "running": True}
            except OSError:
                pass
        if not executable_exists(APPS_SCRIPT):
            return 500, {
                "ok": False,
                "error": "Brak skryptu instalatora w obrazie (/usr/local/bin/streamhost-apps.sh).",
            }
        log_path = app_log_path(app)
        try:
            log_path.parent.mkdir(parents=True, exist_ok=True)
            log_handle = open(log_path, "wb")
        except OSError as exc:
            return 500, {"ok": False, "error": f"Nie mogę otworzyć logu instalacji: {exc}"}
        try:
            proc = subprocess.Popen(
                [APPS_SCRIPT, "install", app],
                stdout=log_handle,
                stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL,
                start_new_session=True,
                env=os.environ.copy(),
            )
        except OSError as exc:
            log_handle.close()
            return 500, {"ok": False, "error": f"Nie mogę uruchomić instalatora: {exc}"}
        log_handle.close()
        APP_JOBS[app] = {"proc": proc, "started": time.time(), "exit": None}
    return 200, {"ok": True, "started": True}


def app_progress(app: str, installed: bool, installing: bool, exit_code: int | None, lines: list[str]) -> tuple[int, str]:
    if installed:
        return 100, "gotowe"
    if not installing and exit_code not in (None, 0):
        return 100, "błąd instalacji"
    if not installing:
        return 0, "nie zainstalowany"
    text = "\n".join(lines[-60:]).lower()
    stages: list[tuple[str, int, str]] = []
    if app == "steam":
        stages = [
            ("przygotowuję repozytoria", 10, "repozytoria"),
            ("instaluję biblioteki systemowe", 25, "biblioteki systemowe"),
            ("pobieram oficjalny pakiet", 42, "pobieranie pakietu Valve"),
            ("instaluję pakiet", 62, "instalacja zależności (apt)"),
            ("dopisano aplikację", 95, "rejestracja w Sunshine"),
            ("steam: gotowe", 100, "gotowe"),
        ]
    elif app == "prism":
        stages = [
            ("instaluję zależności", 15, "zależności Qt + Java"),
            ("pobieram", 55, "pobieranie Prism Launcher"),
            ("dopisano aplikację", 90, "rejestracja w Sunshine"),
            ("prism launcher: gotowe", 100, "gotowe"),
        ]
    progress, stage = 5, "start instalatora"
    for needle, value, label in stages:
        if needle in text:
            progress, stage = value, label
    if progress >= 100:
        progress = 99
    return progress, stage


def app_status(app: str) -> dict:
    installed = app_installed(app)
    installing = False
    exit_code = None
    with APP_LOCK:
        job = APP_JOBS.get(app)
        if job is not None:
            returncode = job["proc"].poll()
            if returncode is None:
                installing = True
            else:
                job["exit"] = returncode
            exit_code = job["exit"]
    lines = tail_lines(app_log_path(app), 25)
    progress, stage = app_progress(app, installed, installing, exit_code, lines)
    return {
        "name": APP_NAMES.get(app, app),
        "installed": installed,
        "installing": installing,
        "exit": exit_code,
        "progress": progress,
        "stage": stage,
        "log": lines,
    }


# ---------------------------------------------------------------------------
# Sunshine / parowanie
# ---------------------------------------------------------------------------
def _no_redirect_opener() -> urllib.request.OpenerDirector:
    context = ssl._create_unverified_context()

    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: ANN001
            return None

    return urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=context), _NoRedirect()
    )


def sunshine_request(
    method: str, payload: dict | None = None, timeout: float = 5.0
) -> tuple[int, str]:
    """Wywołanie lokalnego REST API Sunshine. -1 = błąd połączenia."""
    password = read_sunshine_pass()
    if not password:
        return 0, (
            "Sunshine nie ma jeszcze wygenerowanego hasła Web UI — poczekaj chwilę "
            "po starcie kontenera."
        )
    token = base64.b64encode(f"{SUNSHINE_USER}:{password}".encode("utf-8")).decode("ascii")
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Accept": "application/json",
        "Authorization": f"Basic {token}",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        f"{SUNSHINE_API}/api/pin", data=data, method=method, headers=headers
    )
    try:
        with _no_redirect_opener().open(request, timeout=timeout) as response:
            return response.status, response.read().decode("utf-8", errors="replace")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", errors="replace").strip()
    except urllib.error.URLError as exc:
        return -1, f"Nie mogę połączyć się z Sunshine ({SUNSHINE_API}): {exc.reason}"
    except OSError as exc:
        return -1, f"Błąd połączenia z Sunshine: {exc}"


def _sunshine_http_message(code: int, body: str) -> str:
    if code == 401:
        message = "Sunshine odrzucił hasło Web UI (401) — sprawdź plik .sunshine_webui_pass."
    elif code == 307:
        message = (
            "Sunshine nie ma załadowanego konta Web UI (przekierowanie na /welcome) — "
            "zrestartuj kontener albo odtwórz konto przez streamhost-setup.sh creds."
        )
    elif code == 400:
        message = "Sunshine odrzucił żądanie (400) — sprawdź PIN, pairing_id i nazwę klienta."
    elif code in (404, 405):
        message = "Sunshine nie udostępnia tego endpointu API."
    else:
        message = f"Sunshine zwrócił błąd HTTP {code}."
    if body:
        message += f" {body[:240]}"
    return message


def sunshine_pending() -> dict:
    status, body = sunshine_request("GET", timeout=4)
    if status == 0:
        return {"api_ok": False, "pending": [], "legacy": False, "error": body}
    if status == -1:
        return {"api_ok": False, "pending": [], "legacy": False, "error": body}
    if status in (404, 405):
        return {"api_ok": True, "pending": [], "legacy": True, "error": ""}
    if status != 200:
        return {
            "api_ok": False,
            "pending": [],
            "legacy": False,
            "error": _sunshine_http_message(status, body),
        }
    try:
        parsed = json.loads(body) if body.strip() else None
    except json.JSONDecodeError:
        parsed = None
    if not isinstance(parsed, dict) or not isinstance(parsed.get("pairings"), list):
        return {"api_ok": True, "pending": [], "legacy": True, "error": ""}
    pending: list[dict] = []
    for item in parsed["pairings"]:
        if not isinstance(item, dict):
            continue
        pairing_id = str(item.get("id") or "").strip()
        if not pairing_id:
            continue
        pending.append(
            {
                "id": pairing_id,
                "name": clean_client_name(item.get("name") or ""),
                "address": str(item.get("address") or ""),
            }
        )
    return {"api_ok": True, "pending": pending, "legacy": False, "error": ""}


def cancel_pairing(pairing_id: str) -> dict:
    if not PAIRING_ID_RE.match(pairing_id):
        return {"ok": False, "message": "Nieprawidłowy pairing_id."}
    status, body = sunshine_request("DELETE", {"pairing_id": pairing_id}, timeout=5)
    if status in (404, 405):
        return {
            "ok": False,
            "message": "To wydanie Sunshine nie obsługuje anulowania parowania (starsze API).",
        }
    if status != 200:
        if status == -1 or status == 0:
            return {"ok": False, "message": body}
        return {"ok": False, "message": _sunshine_http_message(status, body)}
    try:
        parsed = json.loads(body) if body.strip() else {}
    except json.JSONDecodeError:
        parsed = {}
    if isinstance(parsed, dict) and parsed.get("status") is False:
        return {
            "ok": False,
            "message": "Nie udało się anulować — sesja parowania mogła już wygasnąć.",
        }
    return {"ok": True, "message": "Anulowano oczekujące parowanie."}


def pair_client(pin: str, name: str, pairing_id: str = "") -> dict:
    chosen_id = pairing_id.strip()
    if chosen_id and not PAIRING_ID_RE.match(chosen_id):
        return {"ok": False, "message": "Nieprawidłowy pairing_id oczekującego klienta."}

    get_status, get_body = sunshine_request("GET", timeout=5)
    pairing: dict | None = None
    legacy_api = False
    if get_status == 0:
        return {"ok": False, "message": get_body}
    if get_status == -1:
        return {"ok": False, "message": get_body}
    if get_status == 200:
        try:
            pending_data = json.loads(get_body) if get_body.strip() else None
        except json.JSONDecodeError:
            pending_data = None
        if isinstance(pending_data, dict) and isinstance(pending_data.get("pairings"), list):
            pending = [p for p in pending_data["pairings"] if isinstance(p, dict) and p.get("id")]
            if not pending:
                return {
                    "ok": False,
                    "message": (
                        "Brak oczekującego klienta Moonlight — najpierw wybierz Add PC "
                        "w Moonlight, a gdy pokaże PIN, wpisz go tutaj (lista oczekujących "
                        "odświeża się automatycznie)."
                    ),
                }
            if chosen_id:
                pairing = next(
                    (p for p in pending if str(p.get("id")) == chosen_id), None
                )
                if pairing is None:
                    return {
                        "ok": False,
                        "message": (
                            "Wybrany klient nie jest już oczekujący (sesja wygasła lub została "
                            "anulowana) — uruchom Add PC w Moonlight ponownie i odśwież listę."
                        ),
                    }
            else:
                pairing = pending[-1]
        else:
            legacy_api = True
    elif get_status in (404, 405):
        legacy_api = True
    else:
        return {"ok": False, "message": _sunshine_http_message(get_status, get_body)}

    if legacy_api:
        chosen_name = clean_client_name(name)
        post_payload = {"pin": pin, "name": chosen_name}
    else:
        assert pairing is not None
        chosen_name = clean_client_name(str(pairing.get("name") or name))
        chosen_id = str(pairing["id"])
        post_payload = {
            "pairing_id": chosen_id,
            "pin": pin,
            "name": chosen_name,
        }

    post_status, post_body = sunshine_request("POST", post_payload, timeout=PAIR_TIMEOUT)
    if post_status == 0:
        return {"ok": False, "message": post_body}
    if post_status == -1:
        if "timed out" in post_body.lower():
            return {
                "ok": False,
                "message": (
                    "Minęło za dużo czasu, zanim Moonlight dokończył parowanie. Zostaw otwarte "
                    "okno z PIN-em w Moonlight, odśwież listę klientów i spróbuj ponownie."
                ),
            }
        return {"ok": False, "message": post_body}
    if post_status != 200:
        return {"ok": False, "message": _sunshine_http_message(post_status, post_body)}

    ok = True
    detail = ""
    try:
        parsed = json.loads(post_body) if post_body.strip() else None
    except json.JSONDecodeError:
        parsed = None
    if isinstance(parsed, dict):
        if "status" in parsed and not parsed.get("status"):
            ok = False
        detail = str(parsed.get("error") or parsed.get("message") or "")
    elif post_body.strip():
        lowered = post_body.strip().lower()
        if lowered in ("false", "error", "invalid pin", "pin failed"):
            ok = False
            detail = post_body.strip()

    if not ok:
        message = (
            "Sunshine odrzucił PIN (albo klient Moonlight przerwał parowanie). "
            "Sprawdź: 1) PIN jest aktualny z okna Moonlight, 2) w Moonlight nadal otwarte jest "
            "okno parowania, 3) wybrany jest właściwy klient z listy oczekujących. "
            "Możesz anulować stary wpis i ponowić Add PC w Moonlight."
        )
        if detail:
            message += f" ({detail[:160]})"
        return {"ok": False, "message": message}
    suffix = f" (ID {chosen_id[:8]}…)" if chosen_id else ""
    return {"ok": True, "message": f"Sparowano klienta „{chosen_name}” z Sunshine{suffix}."}


# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
def build_status() -> dict:
    ts = tailscale_status()
    sun_ok = port_open(SUNSHINE_PORT)
    pass_ready = find_pass_file() is not None
    gpu = gpu_info()
    pending = sunshine_pending()
    return {
        "ok": True,
        "version": "docker-panel-2",
        "system": {
            "x11": {"ok": x11_ok(), "display": DISPLAY},
            "sunshine": {"ok": sun_ok, "port": SUNSHINE_PORT},
            "audio": {"ok": audio_ok()},
            "gpu": gpu,
            "tun": {"ok": ts["tun"]},
        },
        "tailscale": ts,
        "tunnel": tunnel_status(),
        "sunshine": {
            "pass_ready": pass_ready,
            "api": SUNSHINE_API,
            "api_ok": pending["api_ok"],
            "pending": pending["pending"],
            "legacy_api": pending["legacy"],
            "api_error": pending["error"],
        },
        "apps": {app: app_status(app) for app in APP_NAMES},
    }


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------
HTML_CACHE = {"mtime": 0.0, "body": b""}


def load_html() -> bytes:
    stat = HTML_PATH.stat()
    if HTML_CACHE["body"] and stat.st_mtime == HTML_CACHE["mtime"]:
        return HTML_CACHE["body"]
    body = HTML_PATH.read_bytes()
    HTML_CACHE.update({"mtime": stat.st_mtime, "body": body})
    return body


class PanelHandler(BaseHTTPRequestHandler):
    server_version = "streamhost-panel/2"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        message = fmt % args
        message = re.sub(r"(token=)[^&\s\"]+", r"\1***", message)
        if "/api/status" in message or "/api/health" in message or "/api/logs" in message:
            return
        sys.stdout.write(f"[panel] {self.address_string()} {message}\n")
        sys.stdout.flush()

    def _security_headers(self) -> None:
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cache-Control", "no-store")

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(
        self, status: int, content_type: str, body: bytes, extra_headers: list[tuple[str, str]] | None = None
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in extra_headers or []:
            self.send_header(key, value)
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)

    def _is_tunnel_request(self) -> bool:
        host = (self.headers.get("Host") or "").split(":", 1)[0].strip().lower()
        if host.endswith(".trycloudflare.com"):
            return True
        return bool(self.headers.get("Cf-Connecting-Ip")) or bool(self.headers.get("Cf-Ray"))

    def _basic_authorized(self) -> bool:
        if not PANEL_PASSWORD:
            return False
        header = self.headers.get("Authorization", "")
        if not header.startswith("Basic "):
            return False
        try:
            decoded = base64.b64decode(header[6:].strip()).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            return False
        user, sep, password = decoded.partition(":")
        if not sep:
            return False
        return hmac.compare_digest(user, PANEL_USER) and hmac.compare_digest(
            password, PANEL_PASSWORD
        )

    def _cookie_authorized(self) -> bool:
        if not tunnel_enabled():
            return False
        token = public_token()
        if not token:
            return False
        cookie_header = self.headers.get("Cookie", "")
        for part in cookie_header.split(";"):
            name, sep, value = part.strip().partition("=")
            if sep and name == TOKEN_COOKIE and hmac.compare_digest(value.strip(), token):
                return True
        return False

    def _authorized(self) -> bool:
        if self._basic_authorized():
            return True
        if self._cookie_authorized():
            return True
        if not PANEL_PASSWORD and not self._is_tunnel_request():
            return True
        return False

    def _require_auth(self) -> bool:
        if self._authorized():
            return True
        if not PANEL_PASSWORD and self._is_tunnel_request():
            body = (
                "<!doctype html><html lang=\"pl\"><meta charset=\"utf-8\">"
                "<title>streamhost — brak tokenu</title>"
                "<body style=\"font-family:monospace;background:#0a0a0b;color:#ececee;padding:32px;line-height:1.6\">"
                "<h2 style=\"color:#fab283\">Ten link wymaga tokenu dostępu</h2>"
                "<p>Otwórz pełny adres panelu z parametrem <code>?token=…</code> "
                "(skopiuj go z panelu na hoście albo z <code>docker logs streamhost</code>).</p>"
                "</body></html>"
            ).encode("utf-8")
            self._send_bytes(403, "text/html; charset=utf-8", body)
            return False
        body = json.dumps({"ok": False, "error": "Wymagane uwierzytelnienie."}).encode("utf-8")
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="streamhost", charset="UTF-8"')
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)
        return False

    def _maybe_token_login(self) -> bool:
        """Zamienia ?token=... na cookie sesji i przekierowuje bez tokenu w URL."""
        if not tunnel_enabled():
            return False
        parsed = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        supplied = (query.get("token") or [""])[0]
        if not supplied:
            return False
        expected = public_token()
        if not expected or not hmac.compare_digest(supplied, expected):
            return False
        remaining = [(k, v) for k, vs in query.items() if k != "token" for v in vs]
        new_query = urllib.parse.urlencode(remaining)
        location = parsed.path or "/"
        if new_query:
            location += "?" + new_query
        cookie = f"{TOKEN_COOKIE}={expected}; HttpOnly; SameSite=Lax; Path=/; Max-Age=2592000"
        self.send_response(302)
        self.send_header("Set-Cookie", cookie)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self._security_headers()
        self.end_headers()
        return True

    def _read_json(self) -> tuple[int, dict | None, str]:
        raw_length = self.headers.get("Content-Length", "0")
        try:
            length = int(raw_length)
        except ValueError:
            return 400, None, "Nieprawidłowy nagłówek Content-Length."
        if length < 0 or length > 65536:
            return 413, None, "Żądanie jest za duże."
        try:
            body = self.rfile.read(length) if length else b""
            data = json.loads(body.decode("utf-8")) if body else {}
        except (OSError, UnicodeDecodeError, json.JSONDecodeError):
            return 400, None, "Nieprawidłowy JSON w żądaniu."
        if not isinstance(data, dict):
            return 400, None, "Oczekiwano obiektu JSON."
        return 200, data, ""

    def do_GET(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        # healthcheck Dockera nie może wymagać hasła panelu
        if path == "/api/health":
            self._send_json(200, {"ok": True})
            return
        if self._maybe_token_login():
            return
        if not self._require_auth():
            return
        if path in ("/", "/index.html"):
            try:
                body = load_html()
            except OSError:
                self._send_json(500, {"ok": False, "error": "Brak pliku panelu HTML."})
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header(
                "Content-Security-Policy",
                "default-src 'self'; script-src 'self' 'unsafe-inline'; "
                "style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
                "connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'",
            )
            self._security_headers()
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/api/status":
            try:
                self._send_json(200, build_status())
            except Exception as exc:  # noqa: BLE001
                sys.stdout.write(f"[panel] błąd statusu: {exc}\n")
                self._send_json(500, {"ok": False, "error": "Nie udało się zebrać statusu."})
            return
        if path == "/api/logs":
            query = urllib.parse.parse_qs(parsed.query)
            source = (query.get("source") or ["docker"])[0]
            try:
                limit = int((query.get("lines") or ["200"])[0])
            except ValueError:
                limit = 200
            code, payload = logs_payload(source, limit)
            self._send_json(code, payload)
            return
        self._send_json(404, {"ok": False, "error": "Nie znaleziono."})

    def do_POST(self) -> None:  # noqa: N802
        if not self._require_auth():
            return
        path = urllib.parse.urlsplit(self.path).path
        allowed = (
            "/api/tailscale/up",
            "/api/pair",
            "/api/pair/cancel",
            "/api/apps/install",
            "/api/tunnel/restart",
        )
        if path not in allowed:
            self._send_json(404, {"ok": False, "error": "Nie znaleziono."})
            return
        status_code, body, error = self._read_json()
        if status_code != 200 or body is None:
            self._send_json(status_code, {"ok": False, "error": error})
            return

        if path == "/api/tailscale/up":
            hostname = str(body.get("hostname") or DEFAULT_TS_HOSTNAME).strip()
            authkey = str(body.get("authkey") or "").strip()
            if not HOSTNAME_RE.match(hostname):
                self._send_json(
                    400,
                    {
                        "ok": False,
                        "error": "Nazwa hosta: litery, cyfry i myślniki (max 63 znaki).",
                    },
                )
                return
            if authkey and not AUTHKEY_RE.match(authkey):
                self._send_json(
                    400,
                    {"ok": False, "error": "Auth key powinien zaczynać się od tskey-."},
                )
                return
            result = start_tailscale_up(hostname, authkey)
            self._send_json(200 if result.get("ok") else 503, result)
            return

        if path == "/api/pair":
            pin = str(body.get("pin") or "").strip()
            name = clean_client_name(str(body.get("name") or ""))
            pairing_id = str(body.get("pairing_id") or "").strip()
            if not PIN_RE.match(pin):
                self._send_json(
                    400,
                    {"ok": False, "message": "PIN musi mieć dokładnie 4 cyfry."},
                )
                return
            if pairing_id and not PAIRING_ID_RE.match(pairing_id):
                self._send_json(
                    400,
                    {"ok": False, "message": "Nieprawidłowy pairing_id."},
                )
                return
            result = pair_client(pin, name, pairing_id)
            self._send_json(200, result)
            return

        if path == "/api/pair/cancel":
            pairing_id = str(body.get("pairing_id") or "").strip()
            if not PAIRING_ID_RE.match(pairing_id):
                self._send_json(400, {"ok": False, "message": "Nieprawidłowy pairing_id."})
                return
            result = cancel_pairing(pairing_id)
            self._send_json(200, result)
            return

        if path == "/api/apps/install":
            app = str(body.get("app") or "").strip().lower()
            code, result = start_app_install(app)
            self._send_json(code, result)
            return

        if path == "/api/tunnel/restart":
            result = start_tunnel(force=True)
            self._send_json(200 if result.get("ok") else 503, result)
            return


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def main() -> int:
    if not HTML_PATH.is_file():
        print(f"[panel] BŁĄD: brak pliku {HTML_PATH}", file=sys.stderr)
        return 1
    server = ReusableThreadingHTTPServer((PANEL_LISTEN, PANEL_PORT), PanelHandler)
    auth = "basic auth: tak" if PANEL_PASSWORD else "basic auth: nie"
    print(
        f"[panel] streamhost panel na http://{PANEL_LISTEN}:{PANEL_PORT} ({auth})",
        flush=True,
    )
    if tunnel_enabled():
        if tunnel_binary_path():
            print("[panel] uruchamiam tymczasowy publiczny URL (cloudflared quick tunnel)", flush=True)
            result = start_tunnel()
            if not result.get("ok"):
                print(f"[panel] uwaga: tunel: {result.get('error')}", flush=True)
        else:
            print("[panel] uwaga: brak cloudflared — tunel publiczny niedostępny", flush=True)
    else:
        print("[panel] tunel publiczny wyłączony (STREAMHOST_TUNNEL=0)", flush=True)
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
