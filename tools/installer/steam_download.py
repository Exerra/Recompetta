#!/usr/bin/env python3
"""
On-demand Steam game downloader helper for Recompetta Installer.app.

Downloads and SHA-256 verifies the official native Apple Silicon release of
SteamRE/DepotDownloader on demand, runs it in a PTY (with ECHO disabled so
passwords can never leak into logs), parses QR code matrices, Steam Guard
prompts, and chunk-level download progress, and speaks a simple line-based
protocol with the native Cocoa installer UI.

Protocol (stdout -> GUI):
    STATUS:<text>
    PROGRESS:<pct|-1>:<text>
    QR:<N>:<row0>|<row1>|...          (N rows of N '0'/'1' chars; 1 = dark)
    PROMPT:GUARD_DEVICE:<msg>
    PROMPT:GUARD_EMAIL:<msg>
    PROMPT:MOBILE_CONFIRM:<msg>
    LOG:<sanitized line>
    DONE:<dest_dir>
    ERROR:<friendly message>

Protocol (stdin -> helper):
    PASSWORD:<password>
    GUARD:<code>
"""
import argparse
import codecs
import hashlib
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import threading
import time
import zipfile
from typing import Optional

DEPOT_DOWNLOADER_TAG = "DepotDownloader_3.4.0"
DEPOT_DOWNLOADER_URL = (
    f"https://github.com/SteamRE/DepotDownloader/releases/download/"
    f"{DEPOT_DOWNLOADER_TAG}/DepotDownloader-macos-arm64.zip"
)
DEPOT_DOWNLOADER_ZIP_SIZE = 32245964
DEPOT_DOWNLOADER_SHA256 = (
    "60e80c7c496f3f9a079cd3c62036b35d088c27bc0149baf38f009eb57a52f6a5"
)

BAYONETTA_APP_ID = "460790"
BAYONETTA_DEPOT_ID = "460792"
# Bayonetta depot 460792 is ~12.9 GiB (~13.84 GB) on disk; require ~14.5 GB effective space.
REQUIRED_BYTES = int(14.5 * 1024 * 1024 * 1024)

_emit_lock = threading.Lock()
_child_proc: Optional[subprocess.Popen] = None
_cancelled = False


def emit(tag: str, payload: str = "") -> None:
    line = f"{tag}:{payload}" if payload != "" else tag
    line = line.replace("\r", " ").replace("\n", " ")
    with _emit_lock:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def emit_status(msg: str) -> None:
    emit("STATUS", msg)


def emit_progress(pct: int, msg: str) -> None:
    if pct >= 0:
        pct = max(0, min(100, int(pct)))
    emit("PROGRESS", f"{pct}:{msg}")


def emit_log(msg: str) -> None:
    msg = msg.strip()
    if msg:
        emit("LOG", msg)


def terminate_child() -> None:
    global _child_proc
    proc = _child_proc
    if proc is None or proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except OSError:
        try:
            proc.terminate()
        except OSError:
            pass
    try:
        proc.wait(timeout=2.0)
    except Exception:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass


def _handle_signal(signum, frame):
    global _cancelled
    _cancelled = True
    terminate_child()
    sys.exit(130)


def tools_cache_dir() -> str:
    home = os.path.expanduser("~")
    return os.path.join(
        home, "Library", "Application Support", "Bayonetta", "tools", DEPOT_DOWNLOADER_TAG
    )


def default_steam_download_dir() -> str:
    home = os.path.expanduser("~")
    return os.path.join(
        home, "Library", "Application Support", "Bayonetta", "SteamDownload"
    )


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest().lower()


def ensure_depot_downloader() -> str:
    tool_dir = tools_cache_dir()
    bin_path = os.path.join(tool_dir, "DepotDownloader")
    marker_path = os.path.join(tool_dir, ".verified_sha256")

    if os.path.isfile(bin_path) and os.access(bin_path, os.X_OK) and os.path.isfile(marker_path):
        try:
            with open(marker_path, "r", encoding="utf-8") as mf:
                if mf.read().strip().lower() == DEPOT_DOWNLOADER_SHA256:
                    emit_log(f"Using cached DepotDownloader ({DEPOT_DOWNLOADER_TAG}).")
                    return bin_path
        except OSError:
            pass

    parent = os.path.dirname(tool_dir)
    os.makedirs(parent, exist_ok=True)
    zip_part = os.path.join(parent, f"{DEPOT_DOWNLOADER_TAG}.zip.part")
    stage_dir = os.path.join(parent, f".{DEPOT_DOWNLOADER_TAG}.staging.{os.getpid()}")

    if os.path.exists(zip_part):
        try:
            os.unlink(zip_part)
        except OSError:
            pass
    if os.path.exists(stage_dir):
        shutil.rmtree(stage_dir, ignore_errors=True)

    emit_status(f"Downloading DepotDownloader ({DEPOT_DOWNLOADER_TAG})…")
    emit_progress(0, "Downloading DepotDownloader from GitHub…")
    emit_log(f"Fetching {DEPOT_DOWNLOADER_URL}")

    curl_bin = "/usr/bin/curl" if os.path.isfile("/usr/bin/curl") else (shutil.which("curl") or "curl")
    proc = subprocess.Popen(
        [
            curl_bin,
            "-fSL",
            "--connect-timeout", "20",
            "--retry", "2",
            "--retry-delay", "2",
            "-o", zip_part,
            DEPOT_DOWNLOADER_URL,
        ],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    global _child_proc
    _child_proc = proc

    try:
        while proc.poll() is None:
            if _cancelled:
                terminate_child()
                raise RuntimeError("Cancelled.")
            if os.path.isfile(zip_part):
                got = os.path.getsize(zip_part)
                pct = min(99, int((got / DEPOT_DOWNLOADER_ZIP_SIZE) * 100))
                mb_got = got / (1024 * 1024)
                mb_tot = DEPOT_DOWNLOADER_ZIP_SIZE / (1024 * 1024)
                emit_progress(pct, f"Downloading DepotDownloader ({mb_got:.1f} / {mb_tot:.1f} MB)…")
            time.sleep(0.15)
        stderr_out = (proc.stderr.read() if proc.stderr else "").strip()
        if proc.returncode != 0:
            raise RuntimeError(
                f"Failed to download DepotDownloader from GitHub (curl exit {proc.returncode})."
                + (f" {stderr_out}" if stderr_out else "")
            )
    finally:
        _child_proc = None

    emit_progress(-1, "Verifying DepotDownloader SHA-256 checksum…")
    digest = sha256_file(zip_part)
    if digest != DEPOT_DOWNLOADER_SHA256:
        try:
            os.unlink(zip_part)
        except OSError:
            pass
        raise RuntimeError(
            "DepotDownloader checksum verification failed!\n"
            f"Expected: {DEPOT_DOWNLOADER_SHA256}\n"
            f"Actual:   {digest}"
        )
    emit_log(f"Verified SHA-256: {digest}")

    emit_progress(-1, "Extracting DepotDownloader…")
    os.makedirs(stage_dir, exist_ok=True)
    try:
        with zipfile.ZipFile(zip_part, "r") as zf:
            for member in zf.infolist():
                # Prevent zip-slip path traversal
                dest_member = os.path.realpath(os.path.join(stage_dir, member.filename))
                if not dest_member.startswith(os.path.realpath(stage_dir) + os.sep):
                    raise RuntimeError("Unexpected path inside DepotDownloader archive.")
            zf.extractall(stage_dir)
    finally:
        try:
            os.unlink(zip_part)
        except OSError:
            pass

    staged_bin = os.path.join(stage_dir, "DepotDownloader")
    if not os.path.isfile(staged_bin):
        shutil.rmtree(stage_dir, ignore_errors=True)
        raise RuntimeError("DepotDownloader executable not found inside downloaded archive.")

    os.chmod(staged_bin, 0o755)
    subprocess.call(
        ["xattr", "-dr", "com.apple.quarantine", stage_dir],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    with open(os.path.join(stage_dir, ".verified_sha256"), "w", encoding="utf-8") as mf:
        mf.write(DEPOT_DOWNLOADER_SHA256 + "\n")

    if os.path.exists(tool_dir):
        shutil.rmtree(tool_dir, ignore_errors=True)
    os.rename(stage_dir, tool_dir)
    emit_log(f"Installed DepotDownloader to {bin_path}")
    return bin_path


def dir_size_bytes(path: str) -> int:
    if not os.path.isdir(path):
        return 0
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    return total


def check_disk_space(dest_dir: str) -> None:
    probe = dest_dir
    while probe and not os.path.exists(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            break
        probe = parent
    usage = shutil.disk_usage(probe or "/")
    existing = dir_size_bytes(dest_dir)
    effective_free = usage.free + existing
    if effective_free < REQUIRED_BYTES:
        need_gb = REQUIRED_BYTES / (1024 ** 3)
        have_gb = effective_free / (1024 ** 3)
        raise RuntimeError(
            f"Not enough free disk space in {probe}. "
            f"Bayonetta requires ~{need_gb:.1f} GB free, but only {have_gb:.1f} GB is available."
        )


def validate_downloaded_game(dest_dir: str) -> None:
    exe_path = os.path.join(dest_dir, "Bayonetta.exe")
    cpk_path = os.path.join(dest_dir, "data", "data13.cpk")
    if not os.path.isfile(exe_path):
        raise RuntimeError(
            f"Download finished, but Bayonetta.exe was not found in {dest_dir}."
        )
    if not os.path.isfile(cpk_path):
        raise RuntimeError(
            f"Download finished, but data/data13.cpk was not found in {dest_dir}."
        )
    with open(exe_path, "rb") as f:
        hdr = f.read(0x40)
    if len(hdr) < 0x40 or hdr[:2] != b"MZ":
        raise RuntimeError("Downloaded Bayonetta.exe appears corrupted (missing MZ header).")


# Regexes for ANSI/OSC sequences
_OSC_PROGRESS_RE = re.compile(r"\x1b\]9;4;(\d+);(\d+)\x07")
_ANSI_CSI_OSC_RE = re.compile(r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[=><()])")
_FILE_PCT_RE = re.compile(r"^\s*(\d+(?:\.\d+)?)%\s+(.+)$")


def strip_ansi(text: str) -> str:
    return _ANSI_CSI_OSC_RE.sub("", text)


def parse_qr_lines(qr_lines: list[str]) -> Optional[tuple[int, list[str]]]:
    """Convert DepotDownloader AsciiQRCode lines (2 chars per module: '  ' or '██')
    into an N x N matrix of '0' (light) and '1' (dark)."""
    if not qr_lines:
        return None
    raw_w = len(qr_lines[0])
    if raw_w < 20 or raw_w % 2 != 0:
        return None
    n = raw_w // 2
    if len(qr_lines) != n:
        return None

    # Auto-detect quiet-zone polarity from top-left corner (always light/white)
    quiet_pair = qr_lines[0][0:2]
    rows: list[str] = []
    for ln in qr_lines:
        if len(ln) != raw_w:
            return None
        bits = []
        for x in range(0, raw_w, 2):
            pair = ln[x : x + 2]
            bits.append("0" if pair == quiet_pair else "1")
        rows.append("".join(bits))
    return n, rows


def classify_friendly_error(recent_lines: list[str], rc: int) -> str:
    joined = "\n".join(recent_lines)
    low = joined.lower()

    if "is not available from this account" in low:
        return (
            "This Steam account does not own Bayonetta (App ID 460790). "
            "Please sign in with a Steam account that owns the game."
        )
    if "invalidpassword" in low:
        return "Incorrect Steam username or password. Please check your credentials and try again."
    if "ratelimitexceeded" in low or "accountloginfailed" in low:
        return "Steam temporarily rate-limited sign-in attempts. Please wait a few minutes and try again."
    if "twofactorcodemismatch" in low:
        return "The Steam Guard code was incorrect or expired. Please try again."
    if "expired" in low and ("qr" in low or "auth" in low or "session" in low):
        return "The Steam sign-in session expired. Please try again."
    if "accountdisabled" in low or "accountlocked" in low:
        return "Steam reported that this account is locked or disabled."
    if "noconnection" in low or "unable to connect" in low or "serviceunavailable" in low:
        return "Could not connect to Steam servers. Check your internet connection and try again."

    # Fallback: pick the most informative error line from DepotDownloader
    for ln in reversed(recent_lines):
        s = ln.strip()
        if any(k in s.lower() for k in ("failed", "error:", "unable to", "not available", "denied")):
            return s
    return f"Steam download failed (exit code {rc}). Check the log for details."


class StdinController:
    """Background reader for PASSWORD:<...> and GUARD:<...> commands on stdin."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self.password: Optional[str] = None
        self.guard_queue: list[str] = []
        self.eof = False
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def _run(self) -> None:
        try:
            for raw in sys.stdin:
                line = raw.rstrip("\r\n")
                with self._cond:
                    if line.startswith("PASSWORD:"):
                        self.password = line[len("PASSWORD:") :]
                        self._cond.notify_all()
                    elif line.startswith("GUARD:"):
                        self.guard_queue.append(line[len("GUARD:") :].strip())
                        self._cond.notify_all()
        except Exception:
            pass
        finally:
            with self._cond:
                self.eof = True
                self._cond.notify_all()

    def pop_password(self, timeout: float = 5.0) -> Optional[str]:
        deadline = time.monotonic() + timeout
        with self._cond:
            while self.password is None and not self.eof:
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return None
                self._cond.wait(rem)
            pw = self.password
            self.password = None
            return pw

    def pop_guard_nowait(self) -> Optional[str]:
        with self._cond:
            if self.guard_queue:
                return self.guard_queue.pop(0)
            return None


def run_depot_downloader(
    dd_bin: str,
    mode: str,
    dest_dir: str,
    username: Optional[str],
    no_mobile: bool,
    app_id: str,
    depot_id: str,
) -> None:
    os.makedirs(dest_dir, exist_ok=True)
    stdin_ctrl = StdinController()

    cmd = [
        dd_bin,
        "-app", app_id,
        "-depot", depot_id,
        "-dir", dest_dir,
        "-max-downloads", "8",
    ]
    if mode == "qr":
        cmd.append("-qr")
    else:
        if not username:
            raise RuntimeError("Steam username is required.")
        cmd.extend(["-username", username])
        if no_mobile:
            cmd.append("-no-mobile")

    master_fd, slave_fd = pty.openpty()

    # Disable ECHO on the PTY slave so typed passwords/codes NEVER appear in output!
    try:
        attrs = termios.tcgetattr(slave_fd)
        attrs[3] = attrs[3] & ~termios.ECHO
        termios.tcsetattr(slave_fd, termios.TCSANOW, attrs)
    except Exception:
        pass

    env = os.environ.copy()
    env["TERM"] = "xterm-256color"
    env["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1"

    emit_status("Connecting to Steam…")
    emit_progress(-1, "Connecting to Steam…")
    emit_log(f"Starting DepotDownloader ({mode} mode) for App {app_id} / Depot {depot_id}…")

    proc = subprocess.Popen(
        cmd,
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        env=env,
        close_fds=True,
        start_new_session=True,
    )
    os.close(slave_fd)

    global _child_proc
    _child_proc = proc

    text_buf = ""
    utf8_dec = codecs.getincrementaldecoder("utf-8")(errors="replace")
    recent_lines: list[str] = []

    collecting_qr = False
    qr_lines: list[str] = []
    qr_expected_len = 0

    password_sent = False
    suppress_password_echo = False
    waiting_guard = False
    download_started = False
    last_osc_pct = -1
    last_file_rel = ""

    def handle_osc_progress(raw_chunk: str) -> str:
        nonlocal last_osc_pct, download_started
        for m in _OSC_PROGRESS_RE.finditer(raw_chunk):
            state = int(m.group(1))
            pct = int(m.group(2))
            if state == 1:
                download_started = True
                if pct != last_osc_pct:
                    last_osc_pct = pct
                    detail = f"Downloading Bayonetta ({pct}%)…"
                    if last_file_rel:
                        detail = f"Downloading Bayonetta ({pct}%) — {last_file_rel}"
                    emit_progress(pct, detail)
            elif state == 3 and not download_started:
                emit_progress(-1, "Preparing download manifest…")
        return _OSC_PROGRESS_RE.sub("", raw_chunk)

    def check_unterminated_prompt(pending: str) -> None:
        nonlocal password_sent, suppress_password_echo, waiting_guard
        clean = strip_ansi(pending)

        if (
            mode == "credentials"
            and not password_sent
            and "Enter account password for" in clean
            and clean.rstrip().endswith(":")
        ):
            pw = stdin_ctrl.pop_password(timeout=5.0)
            if pw is None:
                raise RuntimeError("No password was provided.")
            suppress_password_echo = True
            password_sent = True
            emit_status("Signing in to Steam…")
            # Brief yield so .NET enters Console.ReadKey(true) cleanly
            time.sleep(0.08)
            os.write(master_fd, (pw + "\r").encode("utf-8"))
            return

        if not waiting_guard:
            if "2-factor auth code from your authenticator app:" in clean:
                waiting_guard = True
                emit("PROMPT:GUARD_DEVICE", "Enter the 5-character Steam Guard code from your authenticator app:")
            elif "auth code sent to the email at" in clean and clean.rstrip().endswith(":"):
                waiting_guard = True
                m = re.search(r"email at ([^:]+):", clean)
                email = m.group(1).strip() if m else "your email"
                emit("PROMPT:GUARD_EMAIL", f"Enter the Steam Guard code sent to {email}:")
            elif "authentication code sent to your email address:" in clean:
                waiting_guard = True
                emit("PROMPT:GUARD_EMAIL", "Enter the Steam Guard code sent to your email address:")

    def process_complete_line(raw_line: str) -> None:
        nonlocal collecting_qr, qr_lines, qr_expected_len
        nonlocal suppress_password_echo, waiting_guard, download_started, last_file_rel, last_osc_pct

        clean = strip_ansi(raw_line).rstrip("\r")

        # Suppress masked password asterisks or prompt line
        if suppress_password_echo:
            if set(clean.strip()) <= {"*"} or "Enter account password for" in clean:
                return
            suppress_password_echo = False

        # QR block collection
        if collecting_qr:
            if clean and set(clean) <= {" ", "█"} and len(clean) >= 20 and len(clean) % 2 == 0:
                if qr_expected_len == 0:
                    qr_expected_len = len(clean) // 2
                qr_lines.append(clean)
                if len(qr_lines) == qr_expected_len:
                    parsed = parse_qr_lines(qr_lines)
                    collecting_qr = False
                    qr_lines = []
                    qr_expected_len = 0
                    if parsed is not None:
                        n, rows = parsed
                        emit("QR", f"{n}:{'|'.join(rows)}")
                        emit_status("Scan the QR code with the Steam Mobile App.")
                        emit_progress(-1, "Waiting for Steam Mobile App sign-in…")
                return
            else:
                # Unexpected non-QR line ended QR capture
                collecting_qr = False
                qr_lines = []
                qr_expected_len = 0

        if "Use the Steam Mobile App to sign in with this QR code:" in clean:
            collecting_qr = True
            qr_lines = []
            qr_expected_len = 0
            return

        if "The QR code has changed:" in clean:
            emit_status("Refreshing QR code…")
            return

        stripped = clean.strip()
        if not stripped:
            return

        # Keep recent non-QR lines for friendly error classification
        recent_lines.append(stripped)
        if len(recent_lines) > 80:
            recent_lines.pop(0)

        # Avoid logging password prompt text
        if "Enter account password for" not in stripped:
            emit_log(stripped)

        if "Use the Steam Mobile App to confirm your sign in" in stripped:
            emit("PROMPT:MOBILE_CONFIRM", "Approve the sign-in request in your Steam Mobile App…")
            emit_status("Waiting for Steam Mobile App confirmation…")
            emit_progress(-1, "Approve sign-in in the Steam Mobile App…")
        elif "The previous 2-factor auth code you have provided is incorrect" in stripped:
            waiting_guard = False
            emit_status("That Steam Guard code was incorrect — please try again.")
        elif "Got " in stripped and "licenses for account" in stripped:
            emit_status("Signed in! Fetching Bayonetta manifest…")
            emit_progress(-1, "Fetching Bayonetta depot manifest…")
        elif "Downloading depot" in stripped and "manifest" in stripped:
            emit_status("Downloading Bayonetta manifest…")
            emit_progress(-1, "Downloading Bayonetta depot manifest…")
        elif stripped.startswith("Downloading depot "):
            download_started = True
            emit_status("Downloading Bayonetta (~10.5 GB)…")
            emit_progress(max(0, last_osc_pct), "Downloading Bayonetta…")
        elif stripped.startswith("Validating "):
            rel = os.path.relpath(stripped[len("Validating "):].strip(), dest_dir)
            emit_status(f"Validating existing file: {rel}")
        else:
            m_pct = _FILE_PCT_RE.match(stripped)
            if m_pct:
                download_started = True
                fpct = float(m_pct.group(1))
                fpath = m_pct.group(2).strip()
                try:
                    last_file_rel = os.path.relpath(fpath, dest_dir)
                except ValueError:
                    last_file_rel = os.path.basename(fpath)
                ipct = max(last_osc_pct, min(100, int(fpct)))
                last_osc_pct = ipct
                emit_progress(ipct, f"Downloading Bayonetta ({fpct:.1f}%) — {last_file_rel}")

    try:
        while True:
            if _cancelled:
                terminate_child()
                raise RuntimeError("Cancelled.")

            # Forward any pending Steam Guard code from the UI
            if waiting_guard:
                code = stdin_ctrl.pop_guard_nowait()
                if code:
                    waiting_guard = False
                    emit_status("Verifying Steam Guard code…")
                    emit_progress(-1, "Verifying Steam Guard code…")
                    os.write(master_fd, (code + "\r").encode("utf-8"))

            r, _, _ = select.select([master_fd], [], [], 0.1)
            if r:
                try:
                    raw_bytes = os.read(master_fd, 4096)
                except OSError:
                    break
                if not raw_bytes:
                    break
                chunk = utf8_dec.decode(raw_bytes, final=False)
                chunk = handle_osc_progress(chunk)
                text_buf += chunk

                while "\n" in text_buf:
                    line, text_buf = text_buf.split("\n", 1)
                    process_complete_line(line)

                if text_buf:
                    check_unterminated_prompt(text_buf)

            if proc.poll() is not None:
                # Drain any remaining bytes from PTY
                while True:
                    r2, _, _ = select.select([master_fd], [], [], 0.05)
                    if not r2:
                        break
                    try:
                        tail = os.read(master_fd, 4096)
                    except OSError:
                        break
                    if not tail:
                        break
                    chunk = handle_osc_progress(utf8_dec.decode(tail, final=False))
                    text_buf += chunk
                rem_tail = utf8_dec.decode(b"", final=True)
                if rem_tail:
                    text_buf += handle_osc_progress(rem_tail)
                if text_buf:
                    for line in text_buf.splitlines():
                        process_complete_line(line)
                break
    finally:
        try:
            os.close(master_fd)
        except OSError:
            pass
        _child_proc = None

    rc = proc.wait()
    if _cancelled:
        raise RuntimeError("Download cancelled.")
    if rc != 0:
        raise RuntimeError(classify_friendly_error(recent_lines, rc))

    emit_status("Verifying downloaded Bayonetta files…")
    emit_progress(99, "Verifying downloaded Bayonetta files…")
    validate_downloaded_game(dest_dir)
    emit_progress(100, "Bayonetta downloaded successfully!")
    emit("DONE", os.path.abspath(dest_dir))


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    ap = argparse.ArgumentParser(description="Download Bayonetta from Steam via on-demand DepotDownloader.")
    ap.add_argument("--mode", choices=["qr", "credentials"], default="qr")
    ap.add_argument("--dest-dir", default=default_steam_download_dir())
    ap.add_argument("--username", default=None)
    ap.add_argument("--no-mobile", action="store_true")
    ap.add_argument("--app", default=BAYONETTA_APP_ID)
    ap.add_argument("--depot", default=BAYONETTA_DEPOT_ID)
    ap.add_argument("--ensure-tool-only", action="store_true")
    args = ap.parse_args()

    try:
        if not args.ensure_tool_only:
            check_disk_space(args.dest_dir)
        dd_bin = ensure_depot_downloader()
        if args.ensure_tool_only:
            emit("DONE", dd_bin)
            return 0
        run_depot_downloader(
            dd_bin=dd_bin,
            mode=args.mode,
            dest_dir=os.path.abspath(args.dest_dir),
            username=args.username,
            no_mobile=args.no_mobile,
            app_id=args.app,
            depot_id=args.depot,
        )
        return 0
    except Exception as exc:
        if not _cancelled:
            emit("ERROR", str(exc))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
