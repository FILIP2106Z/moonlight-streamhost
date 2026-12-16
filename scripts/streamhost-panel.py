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
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.error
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
    return {
        "name": APP_NAMES.get(app, app),
        "installed": installed,
        "installing": installing,
        "exit": exit_code,
        "log": lines,
    }


# ---------------------------------------------------------------------------
# Sunshine / parowanie
# ---------------------------------------------------------------------------
def pair_client(pin: str, name: str) -> dict:
    password = read_sunshine_pass()
    if not password:
        return {
            "ok": False,
            "message": "Sunshine nie ma jeszcze wygenerowanego hasła Web UI — poczekaj chwilę po starcie kontenera.",
        }
    token = base64.b64encode(f"{SUNSHINE_USER}:{password}".encode("utf-8")).decode("ascii")
    context = ssl._create_unverified_context()

    class _NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: ANN001
            return None

    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=context), _NoRedirect()
    )

    def api_call(method: str, payload: dict | None = None) -> tuple[int, str]:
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
            with opener.open(request, timeout=10) as response:
                return response.status, response.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read().decode("utf-8", errors="replace").strip()

    def http_error(code: int, body: str) -> dict:
        if code == 401:
            message = "Sunshine odrzucił hasło Web UI (401) — sprawdź plik .sunshine_webui_pass."
        elif code == 307:
            message = (
                "Sunshine nie ma załadowanego konta Web UI (przekierowanie na /welcome) — "
                "zrestartuj kontener albo odtwórz konto przez streamhost-setup.sh creds."
            )
        elif code == 400:
            message = "Sunshine odrzucił żądanie (400) — sprawdź PIN i nazwę klienta."
        else:
            message = f"Sunshine zwrócił błąd HTTP {code}."
        if body:
            message += f" {body[:200]}"
        return {"ok": False, "message": message}

    try:
        # Sunshine >= 2026.9: para się przez pairing_id oczekującego klienta.
        get_status, get_body = api_call("GET")
        pairing: dict | None = None
        legacy_api = False
        if get_status == 200:
            try:
                pending_data = json.loads(get_body) if get_body.strip() else None
            except json.JSONDecodeError:
                pending_data = None
            if isinstance(pending_data, dict) and isinstance(pending_data.get("pairings"), list):
                pending = [p for p in pending_data["pairings"] if isinstance(p, dict)]
                if not pending:
                    return {
                        "ok": False,
                        "message": (
                            "Brak oczekującego klienta Moonlight — najpierw wybierz Add PC "
                            "w Moonlight, a gdy pokaże PIN, wpisz go tutaj."
                        ),
                    }
                pairing = pending[0]
                if not pairing.get("id"):
                    return {
                        "ok": False,
                        "message": "Sunshine nie zwrócił pairing_id oczekującego klienta.",
                    }
            else:
                legacy_api = True
        elif get_status in (404, 405):
            # Starsze Sunshine nie ma GET /api/pin — stary format POST {pin, name}.
            legacy_api = True
        else:
            return http_error(get_status, get_body)

        if legacy_api:
            chosen_name = name
            post_payload = {"pin": pin, "name": chosen_name}
        else:
            assert pairing is not None
            chosen_name = str(pairing.get("name") or name or "klient").strip()[:128] or "klient"
            post_payload = {
                "pairing_id": str(pairing["id"]),
                "pin": pin,
                "name": chosen_name,
            }
        post_status, post_body = api_call("POST", post_payload)
    except urllib.error.URLError as exc:
        return {
            "ok": False,
            "message": f"Nie mogę połączyć się z Sunshine ({SUNSHINE_API}): {exc.reason}",
        }
    except OSError as exc:
        return {"ok": False, "message": f"Błąd połączenia z Sunshine: {exc}"}

    if post_status != 200:
        return http_error(post_status, post_body)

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
        message = "Sunshine odrzucił PIN — sprawdź aktualny 4-cyfrowy PIN w Moonlight."
        if detail:
            message += f" ({detail[:160]})"
        return {"ok": False, "message": message}
    return {"ok": True, "message": f"Sparowano klienta „{chosen_name}” z Sunshine."}

# ---------------------------------------------------------------------------
# Status
# ---------------------------------------------------------------------------
def build_status() -> dict:
    ts = tailscale_status()
    sun_ok = port_open(SUNSHINE_PORT)
    pass_ready = find_pass_file() is not None
    gpu = gpu_info()
    return {
        "ok": True,
        "version": "docker-panel-1",
        "system": {
            "x11": {"ok": x11_ok(), "display": DISPLAY},
            "sunshine": {"ok": sun_ok, "port": SUNSHINE_PORT},
            "audio": {"ok": audio_ok()},
            "gpu": gpu,
            "tun": {"ok": ts["tun"]},
        },
        "tailscale": ts,
        "sunshine": {"pass_ready": pass_ready, "api": SUNSHINE_API},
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
    server_version = "streamhost-panel/1"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args) -> None:  # noqa: A003
        message = fmt % args
        if "/api/status" in message or "/api/health" in message:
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

    def _send_bytes(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)

    def _authorized(self) -> bool:
        if not PANEL_PASSWORD:
            return True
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

    def _require_auth(self) -> bool:
        if self._authorized():
            return True
        body = json.dumps({"ok": False, "error": "Wymagane uwierzytelnienie."}).encode("utf-8")
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="streamhost", charset="UTF-8"')
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self._security_headers()
        self.end_headers()
        self.wfile.write(body)
        return False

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
        path = self.path.split("?", 1)[0]
        # healthcheck Dockera nie może wymagać hasła panelu
        if path == "/api/health":
            self._send_json(200, {"ok": True})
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
        self._send_json(404, {"ok": False, "error": "Nie znaleziono."})

    def do_POST(self) -> None:  # noqa: N802
        if not self._require_auth():
            return
        path = self.path.split("?", 1)[0]
        if path not in ("/api/tailscale/up", "/api/pair", "/api/apps/install"):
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
            name = str(body.get("name") or "").strip()
            name = re.sub(r"[\x00-\x1f\x7f]", "", name)[:48] or "klient"
            if not PIN_RE.match(pin):
                self._send_json(
                    400,
                    {"ok": False, "message": "PIN musi mieć dokładnie 4 cyfry."},
                )
                return
            result = pair_client(pin, name)
            self._send_json(200, result)
            return

        if path == "/api/apps/install":
            app = str(body.get("app") or "").strip().lower()
            code, result = start_app_install(app)
            self._send_json(code, result)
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
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
