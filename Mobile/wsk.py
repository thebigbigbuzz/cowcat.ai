#!/usr/bin/env python3
"""wsk.py - interactive workspace chat over LM Studio's local model server.

Zero dependencies (Python 3 stdlib only). Talks to the OpenAI-compatible
endpoint of a running LM Studio server and gives the model workspace tools:
read/write/edit files, list directories, search text, run shell commands.
"""

import argparse
import atexit
import fcntl
import getpass
import hashlib
import http.client
import json
import os
import platform
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

VERSION = "2.9.4"
SCREEN_NAME = "wsk-mobile"  # the one allowed screen session; not configurable
DEFAULT_MODEL = "qwen4-35b-a3b-unsloth-abliterated"  # when nothing else is chosen

# Comfortable reading width for a phone in landscape. Autosize targets the
# terminal's real width; this is the fallback when the pty reports no window
# size (a detached screen before a client attaches). WSK_WIDTH still caps it.
LANDSCAPE_COLS = 100

# ---------------------------------------------------------------- display ---

class Style:
    """Amber CRT palette on black, with dark-blue chrome.

    Truecolor-adjacent 256-color values when the terminal supports them;
    8/16-color fallbacks otherwise. No color on dumb/non-tty terminals;
    --no-color disables everything. OSC 8 hyperlinks are on when color
    works unless WSK_HYPERLINKS=0; WSK_BELL=1 rings at turn completion.
    """

    AMBER_256 = "38;5;214"      # classic P3 phosphor amber
    AMBER_BASIC = "33"
    AMBER_DIM_256 = "2;38;5;214"
    AMBER_DIM_BASIC = "2;33"
    BORDER_256 = "38;5;18"      # dark navy
    BORDER_BASIC = "34"

    def __init__(self, enabled, stream=None):
        stream = stream or sys.stdout
        term = os.environ.get("TERM", "")
        count = self._color_count(stream)
        self.colors = bool(enabled) and term not in ("", "dumb") and count >= 8
        self.c256 = self.colors and count >= 256
        # SGR bold/dim (1/2) are universally available wherever color is;
        # terminfo often lacks a standalone "dim" string even when it works.
        self.bold_ok = self.colors
        self.dim_ok = self.colors
        self.hyperlinks = (self.colors
                           and os.environ.get("WSK_HYPERLINKS", "1") != "0")
        self.bell = os.environ.get("WSK_BELL") == "1"

    @staticmethod
    def _color_count(stream):
        try:
            import curses
            curses.setupterm(fd=stream.fileno())
            return curses.tigetnum("colors") or 0
        except Exception:
            return 256  # assume a capable terminal on a tty

    def wrap(self, code, text):
        if not self.colors or not text:
            return text
        return f"\033[{code}m{text}\033[0m"

    def amber(self, t):
        return self.wrap(self.AMBER_256 if self.c256 else self.AMBER_BASIC, t)

    def amber_dim(self, t):
        code = self.AMBER_DIM_256 if self.c256 else self.AMBER_DIM_BASIC
        return self.wrap(code, t)

    def border(self, t):
        return self.wrap(self.BORDER_256 if self.c256 else self.BORDER_BASIC, t)

    def bold(self, t): return self.wrap("1", t) if self.bold_ok else t
    def magenta(self, t): return self.wrap("35", t)
    def yellow(self, t): return self.wrap("33", t)
    def red(self, t): return self.wrap("31", t)



    def link(self, label, url):
        """OSC 8 hyperlink when supported; the label shows either way."""
        if not self.hyperlinks:
            return label
        return f"\033]8;;{url}\033\\{label}\033]8;;\033\\"


def _term_width():
    try:
        cols = os.get_terminal_size(sys.stdout.fileno()).columns
        return cols if cols > 0 else LANDSCAPE_COLS  # 0 = pty without a size
    except (OSError, ValueError):
        return LANDSCAPE_COLS


def current_width():
    """Live width, autosized to the terminal's real column count.

    Recomputed per line so a client attaching/resizing mid-session (e.g. a
    phone turned sideways or reconnecting) is tracked; stale widths cause
    double-wrapped rows and broken cursor math when the user backspaces.
    The terminal's own width is used as-is; WSK_WIDTH, when set, caps it.
    """
    width = _term_width()
    raw = os.environ.get("WSK_WIDTH")
    if raw:
        try:
            width = min(width, int(raw))
        except ValueError:
            pass  # a malformed override must never break rendering
    return max(width, 20)



def _capture(cmd, timeout=3):
    """Run a short system command; return stripped stdout, or "" on failure."""
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.stdout.strip() if p.returncode == 0 else ""
    except (OSError, subprocess.TimeoutExpired):
        return ""


def system_name():
    """OS label only: host and user names are never displayed or logged."""
    return "local"


def short_system_name():
    return "local"


BIONIC_PKG = "/Applications/LmStudio.app/Contents/Resources/app/package.json"


def lmstudio_version():
    try:
        with open(BIONIC_PKG, encoding="utf-8") as f:
            return str(json.load(f).get("version") or "unknown")
    except (OSError, ValueError):
        return "unknown"


def resource_pairs(root):
    """Best-effort system resources as compact (label, value) pairs."""
    pairs = []
    cores = os.cpu_count() or 0
    try:
        load = os.getloadavg()[0]
        pairs.append(("cpu", f"{cores}c {load:.2f}"))
    except OSError:
        if cores:
            pairs.append(("cpu", f"{cores}c"))
    try:
        mem = int(_capture(["sysctl", "-n", "hw.memsize"]) or 0)
        vm = _capture(["vm_stat"])
        if mem and vm:
            page = 16384
            m = re.search(r"page size of (\d+) bytes", vm)
            if m:
                page = int(m.group(1))
            used = 0
            for key in ("Pages active", "Pages wired down",
                        "Pages occupied by compressor"):
                mm = re.search(key + r":\s+(\d+)", vm)
                if mm:
                    used += int(mm.group(1))
            if used:
                pairs.append(("mem", f"{used * page / 1e9:.1f}/{mem / 1e9:.1f}G"))
    except (OSError, ValueError):
        pass
    try:
        du = shutil.disk_usage(root)
        pairs.append(("disk", f"{du.free / 1e9:.0f}/{du.total / 1e9:.0f}G"))
    except OSError:
        pass
    return pairs


def grid_lines(items, width=None):
    """Lines for (label, value) pairs: two columns, one when narrow."""
    width = max(int(width or current_width()), 20)
    if width < 36:
        out = []
        for k, v in items:
            out += wrap_plain(ascii_plain(f"{k} {v}"), width).splitlines()
        return out
    col = width // 2
    rows = (len(items) + 1) // 2
    out = []
    for i in range(rows):
        k, v = items[i]
        ltxt = ascii_plain(f"{k:<4} {v}")[:col - 1]
        line = ltxt.ljust(col)
        if i + rows < len(items):
            k2, v2 = items[i + rows]
            line += ascii_plain(f"{k2:<4} {v2}")[:width - col]
        out.append(line.rstrip())
    return out


def boxed(style, lines):
    """Dim ASCII box around content, padded to the terminal width.

    Content wraps to the interior width; below 20 columns it prints plain.
    """
    w = current_width()
    if w < 20:
        for l in lines:
            print(style.amber(wrap_plain(ascii_plain(l))))
        return
    inner = w - 4  # "| " + content + " |"
    edge = "+" + "-" * (w - 2) + "+"
    print(style.border(edge))
    for l in lines:
        # Lines are pre-wrapped by the caller; never re-flow here or
        # composed grids would collapse. Overlong lines are truncated.
        l = ascii_plain(l)[:inner]
        print(style.border("| ") + style.amber(l.ljust(inner))
              + style.border(" |"))
    print(style.border(edge))
STAMP_FMT = "%Y-%m-%d %H:%M:%S"

_ESC_RE = re.compile(
    r"\x1b(?:\[[0-9;?]*[A-Za-z]"          # CSI: SGR, EL, ...
    r"|\][^\x07\x1b]*(?:\x07|\x1b\\)"     # OSC: hyperlinks, titles
    r"|\\(?:[()][0-9A-B]|[=>M]))"         # short two-byte escapes
)


def _visible_len(s):
    """Length of `s` in terminal columns, ignoring escape sequences."""
    return len(_ESC_RE.sub("", s))


def _split_visible(s, limit):
    """Split `s` after `limit` visible columns, never inside an escape."""
    i = vi = 0
    while i < len(s) and vi < limit:
        m = _ESC_RE.match(s, i)
        if m:
            i = m.end()
            continue
        i += 1
        vi += 1
    return s[:i], s[i:]

_ASCII_MAP = str.maketrans({
    "\u2018": "'", "\u2019": "'", "\u201c": '"', "\u201d": '"',
    "\u2013": "-", "\u2014": "-", "\u2026": "...", "\u2022": "-",
    "\u00a0": " ", "\u2212": "-", "\u2192": "->", "\u2190": "<-",
    "\u2265": ">=", "\u2264": "<=", "\u00d7": "x",
})

# Drop C0/C1 controls except newline (tabs become spaces). Model output and
# tool results must never smuggle terminal escape sequences into the tty.
_CTRL_MAP = {i: None for i in range(32) if i != 10}
_CTRL_MAP[9] = "    "
_CTRL_MAP[127] = None
_CTRL_MAP[0x9b] = None


def ascii_plain(text):
    """Safe plain ASCII: map unicode punctuation, strip control characters."""
    s = str(text).translate(_ASCII_MAP).translate(_CTRL_MAP)
    return s.encode("ascii", "replace").decode("ascii")


def wrap_plain(text, width=None, indent=""):
    """Word-wrap to `width` columns; escape-aware; hard-breaks long tokens."""
    width = max(int(width or current_width()), 10)
    avail = max(width - len(indent), 10)
    out = []
    for raw in str(text).splitlines() or [""]:
        line = ""
        for word in raw.split():
            while _visible_len(word) > avail:
                if line:
                    out.append(indent + line)
                    line = ""
                head, word = _split_visible(word, avail)
                out.append(indent + head)
            if not word:
                continue
            if not line:
                line = word
            elif _visible_len(line) + 1 + _visible_len(word) <= avail:
                line += " " + word
            else:
                out.append(indent + line)
                line = word
        out.append(indent + line)
    return "\n".join(out)


def _router_script(root):
    """Locate the dispatcher CLI: the workspace copy first, then the app."""
    candidates = [os.environ.get("MODEL_ROUTER_SCRIPT") or "",
                  os.path.join(root, "Dispatcher", "router.py"),
                  "/Applications/cowcat.ai.app/Contents/Resources/Dispatcher/router.py"]
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return None


def _dispatcher_home():
    return (os.environ.get("MODEL_ROUTER_HOME")
            or os.path.expanduser("~/.cowcat.ai/dispatcher"))


def _dispatcher_env():
    env = dict(os.environ)
    env.setdefault("MODEL_ROUTER_HOME", _dispatcher_home())
    # Phone session: the dispatcher routes for speed and caps output.
    env["COWCAT_AI_MOBILE_MODE"] = "1"
    return env


_JOB_CACHE = {"at": 0.0, "jobs": []}


def _queue_from_files():
    """Raw job records straight from state/queue/jobs, or None if absent.

    Reading the directory costs ~2 ms and no extra process; running
    `router.py queue list` for the prompt badge cost 54 MB and 80 ms.
    """
    jobs_dir = os.path.join(_dispatcher_home(), "state", "queue", "jobs")
    try:
        names = sorted(os.listdir(jobs_dir))
    except OSError:
        return None  # unknown layout: fall back to the dispatcher CLI
    raw = []
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(jobs_dir, name), encoding="utf-8") as f:
                job = json.load(f)
        except (OSError, ValueError):
            continue
        if isinstance(job, dict):
            raw.append(job)
    return raw


def queue_snapshot(root, ttl=5.0):
    """Dispatcher queue as [(id, state, model)] - running first.

    Cached briefly: this runs at every prompt and must not slow typing.
    """
    now = time.time()
    if now - _JOB_CACHE["at"] < ttl:
        return _JOB_CACHE["jobs"]
    raw = _queue_from_files()
    if raw is None:
        raw = []
        script = _router_script(root)
        if script:
            try:
                out = subprocess.run([sys.executable, script, "queue", "list", "--json"],
                                     capture_output=True, text=True, timeout=6,
                                     env=_dispatcher_env())
                data = json.loads(out.stdout or "{}")
                raw = data if isinstance(data, list) else data.get("jobs", [])
            except Exception:
                raw = []
    order = {"running": 0, "queued": 1, "failed": 2, "succeeded": 3}
    jobs = []
    for job in raw:
        jobs.append((str(job.get("id", "?")),
                     str(job.get("status", "?")),
                     str(job.get("model", "")).split("/")[-1]))
    jobs.sort(key=lambda j: (order.get(j[1], 9), j[0]))
    _JOB_CACHE.update(at=now, jobs=jobs)
    return jobs


def job_summary(root):
    jobs = queue_snapshot(root)
    counts = {}
    for _, state, _ in jobs:
        if state in ("running", "queued"):
            counts[state] = counts.get(state, 0) + 1
    return counts


def job_badge(counts):
    """Tiny prompt prefix: [2r] / [1r 3q] / empty."""
    parts = []
    if counts.get("running"):
        parts.append(f"{counts['running']}r")
    if counts.get("queued"):
        parts.append(f"{counts['queued']}q")
    return f"[{' '.join(parts)}] " if parts else ""


def print_jobs(style, root):
    jobs = queue_snapshot(root, ttl=0)
    w = current_width()
    if not jobs:
        print(style.amber_dim("  no dispatcher jobs yet"))
        return
    live = [j for j in jobs if j[1] in ("running", "queued")]
    done = [j for j in jobs if j[1] not in ("running", "queued")]
    print(style.border("-" * max(10, min(w, 40))))
    for job_id, state, model in (live + done)[:12]:
        line = f"{job_id:<14} {state:<9} {model}"
        print(style.amber(ascii_plain(line)[:w]))
    extra = len(jobs) - 12
    if extra > 0:
        print(style.amber_dim(f"  ... {extra} older"))
    print(style.amber_dim(f"  {len(live)} live, {len(done)} finished"))


def stamp():
    """Wall-clock timestamp printed after every execution."""
    return time.strftime(STAMP_FMT)


def model_abbrev(model, limit=20):
    """Compact model name: first two hyphen groups, truncated if needed."""
    base = model
    for prefix in ("cloud:", "local:"):
        if base.startswith(prefix):
            base = base[len(prefix):]
            break
    parts = [p for p in base.replace("/", "-").split("-") if p]
    abbrev = "-".join(parts[:2]) if len(parts) >= 2 else base
    return abbrev if len(abbrev) <= limit else abbrev[:limit - 3] + "..."


BIONIC_PROJECTS = os.path.expanduser("~/.lmstudio/apps/lmstudio/projects")
WSK_CONFIG = os.path.join(os.path.expanduser("~/.wsk"), "workspaces.json")


def load_workspace_model(root):
    """The model persisted for this workspace, if any."""
    try:
        with open(WSK_CONFIG, encoding="utf-8") as f:
            return json.load(f).get(os.path.realpath(root))
    except (OSError, ValueError):
        return None


def save_workspace_model(root, model):
    """Persist the model choice for this workspace."""
    data = {}
    try:
        with open(WSK_CONFIG, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        pass
    if not isinstance(data, dict):
        data = {}
    data[os.path.realpath(root)] = model
    try:
        os.makedirs(os.path.dirname(WSK_CONFIG), mode=0o700, exist_ok=True)
        os.chmod(os.path.dirname(WSK_CONFIG), 0o700)
        with open(WSK_CONFIG, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
        os.chmod(WSK_CONFIG, 0o600)
    except OSError:
        pass


def workspace_label(root):
    """The LmStudio project name when `root` lives in one; else its basename."""
    real = os.path.realpath(root)
    try:
        rel = os.path.relpath(real, BIONIC_PROJECTS)
        if not rel.startswith(".."):
            proj = os.path.join(BIONIC_PROJECTS, rel.split(os.sep, 1)[0])
            with open(os.path.join(proj, "project.json"), encoding="utf-8") as f:
                name = ascii_plain(str(json.load(f).get("name") or "")).strip()
            if name:
                return name
    except (OSError, ValueError):
        pass
    return os.path.basename(real.rstrip(os.sep)) or real


def print_trailer(style, model, root, elapsed):
    """End-of-execution line: timestamp, model, workspace, then time.

    Elapsed time is right-aligned and yellow; the rest is dim. Fields are
    dropped or truncated to fit the live terminal width (workspace name
    first, then the model abbreviation).
    """
    ts = stamp()
    m = model_abbrev(model)
    ws = workspace_label(root)
    t = f"{elapsed:.1f}s"
    width = current_width()

    def compose(m_, ws_):
        parts = [ts, m_] + ([ws_] if ws_ else [])
        return " ".join(parts)

    if len(compose(m, ws)) + 2 + len(t) > width:
        ws = ""
    if len(compose(m, ws)) + 2 + len(t) > width:
        room = max(6, width - (len(ts) + 3 + len(t)))
        m = m[:room]
    left = compose(m, ws)
    pad = max(1, width - len(left) - len(t))
    print(style.amber_dim(left) + " " * pad + style.amber(t))


def rule(style, char="-"):
    """Dark-blue section separator at the current terminal width."""
    print(style.border(char * current_width()))


def truncate(text, limit, note="...[truncated]..."):
    if len(text) <= limit:
        return text
    return text[:limit] + f"\n{note} ({len(text) - limit} more chars)"


class PlainRenderer:
    """Streams model output as wrapped plain text: no markdown, no glyphs.

    Lines are buffered until complete, or emitted early when the buffer
    overflows the width so long paragraphs still stream live. Markdown is
    stripped; fenced code is dimmed, indented, and bounded by ASCII marker
    lines. Only stdout is transformed; chat history keeps the raw model text.
    """

    _LINK_RE = re.compile(r"!?\[([^\]]*)\]\(([^)\s]+)\)")
    _STRIKE_RE = re.compile(r"~~(.+?)~~")
    _BOLD_RE = re.compile(r"\*\*(.+?)\*\*")
    _ITALIC_RE = re.compile(r"(?<!\*)\*([^*\n]+)\*(?!\*)")
    _CODE_RE = re.compile(r"`([^`]+)`")
    _HEAD_RE = re.compile(r"^\s*#{1,6}\s+(.*)$")
    _LIST_RE = re.compile(r"^(\s*)([-*+]|\d+\.)\s+(.*)$")
    _HR_RE = re.compile(r"^\s*(-{3,}|\*{3,}|_{3,})\s*$")
    _TABLE_SEP_RE = re.compile(r"^\s*\|?[\s:|-]+\|?\s*$")
    _RULE = "-" * 20

    def __init__(self, style, width=None):
        self.style = style
        self.width = width  # None = track the live terminal width
        self._buf = ""
        self._in_fence = False

    def _w(self):
        return self.width or current_width()

    def _inline(self, s):
        def link(m):
            label = f"{m.group(1)} ({m.group(2)})"
            # Only hyperlink labels that cannot wrap; a split OSC sequence
            # would leak into the next line.
            if _visible_len(label) <= self._w() - 10:
                return self.style.link(label, m.group(2))
            return label
        s = self._LINK_RE.sub(link, s)
        s = self._STRIKE_RE.sub(lambda m: m.group(1), s)
        s = self._BOLD_RE.sub(lambda m: m.group(1), s)
        s = self._ITALIC_RE.sub(lambda m: m.group(1), s)
        s = self._CODE_RE.sub(lambda m: m.group(1), s)
        return s

    def _render(self, line):
        """Transform one source line; None means suppress it entirely."""
        s = ascii_plain(line)
        stripped = s.lstrip()
        if stripped.startswith("```"):
            opening = not self._in_fence
            self._in_fence = opening
            marker = "--- [code] ---" if opening else "--- [/code] ---"
            return self.style.amber_dim(marker)
        if self._in_fence:
            return self.style.amber_dim(wrap_plain(stripped, self._w(), indent="  "))
        if "|" in s and self._TABLE_SEP_RE.match(s):
            return None  # markdown table separator row
        if stripped.startswith("|") and stripped.count("|") > 1:
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            s = "  ".join(c for c in cells if c)
        m = self._HEAD_RE.match(s)
        if m:
            return self.style.amber(wrap_plain(self._inline(m.group(1)), self._w()))
        m = self._LIST_RE.match(s)
        if m:
            lead = "  " * (len(m.group(1)) // 2)
            bullet = m.group(2) if m.group(2)[0].isdigit() else "-"
            return self.style.amber(wrap_plain(self._inline(m.group(3)),
                                               self._w(),
                                               indent=lead + bullet + " "))
        if stripped.startswith(">"):
            return self.style.amber_dim(
                wrap_plain(stripped.lstrip("> ").lstrip(), self._w()))
        if self._HR_RE.match(s):
            return self.style.amber_dim(self._RULE)
        return self.style.amber(wrap_plain(self._inline(s), self._w()))

    def feed(self, text):
        self._buf += text
        out = []
        while True:
            nl = self._buf.find("\n")
            if nl >= 0:
                line, self._buf = self._buf[:nl], self._buf[nl + 1:]
            elif len(self._buf) > self._w():
                cut = self._buf.rfind(" ", 0, self._w())
                if cut <= 0:
                    cut = self._w()
                line, self._buf = self._buf[:cut], self._buf[cut:].lstrip(" ")
            else:
                break
            rendered = self._render(line)
            if rendered is not None:
                out.append(rendered)
        return "".join(x + "\n" for x in out)

    def flush(self):
        if not self._buf:
            return ""
        line, self._buf = self._buf, ""
        rendered = self._render(line)
        return "" if rendered is None else rendered + "\n"

class ThinkingStream:
    """Wraps visible model reasoning at the output width, colored."""

    def __init__(self, style, width=None):
        self.style = style
        self.width = width  # None = track the live terminal width
        self._buf = ""

    def _w(self):
        return self.width or current_width()

    def feed(self, text):
        self._buf += ascii_plain(text)
        out = []
        while True:
            nl = self._buf.find("\n")
            if nl >= 0:
                line, self._buf = self._buf[:nl], self._buf[nl + 1:]
            elif len(self._buf) > self._w():
                cut = self._buf.rfind(" ", 0, self._w())
                if cut <= 0:
                    cut = self._w()
                line, self._buf = self._buf[:cut], self._buf[cut:].lstrip(" ")
            else:
                break
            out.append(self.style.magenta(wrap_plain(line, self._w())))
        return "".join(x + "\n" for x in out)

    def flush(self):
        if not self._buf:
            return ""
        line, self._buf = self._buf, ""
        return self.style.magenta(wrap_plain(line, self._w())) + "\n"


# ------------------------------------------------------------------ tools ---

SKIP_DIRS = {".git", "node_modules", "__pycache__", ".venv", "venv",
             ".DS_Store", "dist", "build", ".next", "target"}

# Files and directories that must never be exposed by the model file tools.
# Shell commands remain approval-gated and are intentionally not subject to this list.
DENIED_BASENAME_PARTS = (".env", "credentials.json", "id_rsa", "id_ed25519",
                        "id_ecdsa", "id_dsa", "secrets.json", "service-account")
# Basenames that start with a denied part but stay readable (`.env.example`).
ALLOWED_BASENAME_EXCEPTIONS = (".env.example",)
# Single path components; `.config/gcloud` is matched as a two-component
# sequence in denied_path() because a split path never contains a separator.
DENIED_DIR_NAMES = {".ssh", ".gnupg", ".aws"}
DENIED_DIR_SEQUENCES = ((".config", "gcloud"),)


class Workspace:
    """File/shell tools confined to a root directory."""

    def __init__(self, root):
        self.root = os.path.realpath(root)

    def safe_path(self, p):
        if not p:
            return None
        full = p if os.path.isabs(p) else os.path.join(self.root, p)
        full = os.path.realpath(full)
        if full != self.root and not full.startswith(self.root + os.sep):
            return None
        return full

    def denied_path(self, path):
        rel = os.path.relpath(path, self.root)
        if rel == ".":
            return False
        parts = [p.lower() for p in rel.split(os.sep)]
        if any(part in DENIED_DIR_NAMES for part in parts):
            return True
        if any(tuple(parts[j:j + len(seq)]) == seq
               for seq in DENIED_DIR_SEQUENCES
               for j in range(len(parts) - len(seq) + 1)):
            return True
        name = os.path.basename(path).lower()
        if any(name == exc or name.startswith(exc + ".")
               for exc in ALLOWED_BASENAME_EXCEPTIONS):
            return False
        return any(part in name for part in DENIED_BASENAME_PARTS)

    # -- individual tools ---------------------------------------------------

    def tool_read_file(self, args):
        path = self.safe_path(args.get("path", ""))
        if path is None:
            return "error: path outside workspace"
        if self.denied_path(path):
            return "error: access denied for sensitive path"
        if not os.path.isfile(path):
            return f"error: no such file: {args['path']}"
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                lines = f.readlines()
        except OSError as e:
            return f"error: {e}"
        start = max(1, int(args.get("start_line", 1) or 1))
        # A page, not the whole file: one bounded unit stays under the history
        # cap, and the header teaches the model how to continue.
        count = min(int(args.get("max_lines", 200) or 200), 5000)
        chunk = lines[start - 1:start - 1 + count]
        body = "".join(f"{start + i}| {ln}" for i, ln in enumerate(chunk))
        shown = start - 1 + len(chunk)
        head = f"{args['path']} ({len(lines)} lines"
        if shown < len(lines):
            head += f"; showing {start}-{shown}, continue at start_line={shown + 1}"
        head += ")\n"
        return truncate(head + (body or "(empty file)"), 100_000)

    def tool_write_file(self, args):
        path = self.safe_path(args.get("path", ""))
        if path is None:
            return "error: path outside workspace"
        if self.denied_path(path):
            return "error: access denied for sensitive path"
        content = args.get("content", "")
        try:
            os.makedirs(os.path.dirname(path) or self.root, exist_ok=True)
            existed = os.path.isfile(path)
            with open(path, "w", encoding="utf-8") as f:
                f.write(content)
        except OSError as e:
            return f"error: {e}"
        lines = content.count("\n") + (1 if content and not content.endswith("\n") else 0)
        return (f"{'updated' if existed else 'created'} {args['path']} "
                f"({len(content)} chars, ~{lines} lines)")

    def tool_edit_file(self, args):
        path = self.safe_path(args.get("path", ""))
        if path is None:
            return "error: path outside workspace"
        if self.denied_path(path):
            return "error: access denied for sensitive path"
        old, new = args.get("old_text", ""), args.get("new_text", "")
        if not old:
            return "error: old_text is empty"
        try:
            with open(path, "r", encoding="utf-8") as f:
                text = f.read()
        except UnicodeDecodeError:
            return ("error: file is not valid UTF-8; edit_file refuses to "
                    "rewrite it lossily")
        except OSError as e:
            return f"error: {e}"
        n = text.count(old)
        if n == 0:
            return "error: old_text not found in file"
        if n > 1:
            return f"error: old_text matches {n} times; must be unique"
        with open(path, "w", encoding="utf-8") as f:
            f.write(text.replace(old, new, 1))
        added = new.count("\n") + 1
        removed = old.count("\n") + 1
        return f"edited {args['path']} (+{added} -{removed} lines)"

    def tool_list_dir(self, args):
        path = self.safe_path(args.get("path", ".") or ".")
        if path is None:
            return "error: path outside workspace"
        if not os.path.isdir(path):
            return f"error: no such directory: {args.get('path', '.')}"
        depth = min(int(args.get("depth", 2) or 2), 4)
        out, count = [], 0
        base_len = len(self.root) + 1
        for dirpath, dirnames, filenames in os.walk(path):
            rel = os.path.relpath(dirpath, self.root)
            level = 0 if rel == "." else rel.count(os.sep) + 1
            if level >= depth:
                dirnames[:] = []
            # Same sensitive-path filter as tool_search: a denied directory
            # is neither listed nor descended into, and denied files are
            # hidden by name (they stay readable only via the allowlist).
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS
                                 and not self.denied_path(os.path.join(dirpath, d)))
            prefix = "" if rel == "." else rel + os.sep
            out.append(f"D {prefix}".rstrip())
            for name in sorted(filenames):
                if name in SKIP_DIRS:
                    continue
                if self.denied_path(os.path.join(dirpath, name)):
                    continue
                count += 1
                if count > 500:
                    out.append("...[too many entries]")
                    return "\n".join(out)
                # Sizes were pure overhead for the model; names carry meaning.
                out.append(f"F {prefix}{name}")
        return truncate("\n".join(out), 50_000)

    def tool_search(self, args):
        pattern = args.get("pattern", "")
        if not pattern:
            return "error: empty pattern"
        try:
            rx = re.compile(pattern)
        except re.error as e:
            return f"error: bad regex: {e}"
        where = self.safe_path(args.get("path", ".") or ".")
        if where is None:
            return "error: path outside workspace"
        if not os.path.exists(where):
            return f"error: no such path: {args.get('path') or '.'}"
        hits, scanned = [], 0
        for dirpath, dirnames, filenames in os.walk(where):
            dirnames[:] = [d for d in sorted(dirnames) if d not in SKIP_DIRS and not self.denied_path(os.path.join(dirpath, d))]
            for name in sorted(filenames):
                full = os.path.join(dirpath, name)
                if self.safe_path(full) is None or self.denied_path(full):
                    continue  # symlink or path escaping the workspace
                try:
                    if os.path.getsize(full) > 1_000_000:
                        continue
                    with open(full, "r", encoding="utf-8", errors="replace") as f:
                        chunk = f.read(4096)
                    if "\0" in chunk:
                        continue  # binary
                    with open(full, "r", encoding="utf-8", errors="replace") as f:
                        for i, line in enumerate(f, 1):
                            scanned += 1
                            if rx.search(line):
                                rel = os.path.relpath(full, self.root)
                                hits.append(f"{rel}:{i}: {line.rstrip()[:200]}")
                                if len(hits) >= 100:
                                    return truncate("\n".join(hits), 50_000)
                except OSError:
                    continue
        return "\n".join(hits) if hits else f"no matches (scanned {scanned} lines)"

    def tool_run_command(self, args):
        cmd = args.get("command", "")
        if not cmd:
            return "error: empty command"
        timeout = min(int(args.get("timeout", 120) or 120), 600)
        env = {**os.environ, "PAGER": "cat"}
        try:
            # start_new_session: the whole process group can be killed on
            # timeout instead of orphaning children of /bin/sh.
            proc = subprocess.Popen(
                cmd, shell=True, cwd=self.root,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, errors="replace", start_new_session=True, env=env)
        except OSError as e:
            return f"error: {e}"
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except (ProcessLookupError, OSError):
                pass
            proc.communicate()
            return f"error: command timed out after {timeout}s and was killed"
        return (f"exit code: {proc.returncode}\n"
                f"--- stdout ---\n{truncate(out or '', 20_000)}\n"
                f"--- stderr ---\n{truncate(err or '', 10_000)}")


# Repeated on every request, so the prose stays terse: names and required
# parameters carry the meaning, and each description is one line.
TOOL_DEFS = [
    {"type": "function", "function": {
        "name": "read_file", "description": "Read a workspace text file as numbered lines; page with start_line.",
        "parameters": {"type": "object", "properties": {
            "path": {"type": "string"}, "start_line": {"type": "integer"},
            "max_lines": {"type": "integer"}},
            "required": ["path"]}}},
    {"type": "function", "function": {
        "name": "write_file", "description": "Create or overwrite a workspace file.",
        "parameters": {"type": "object", "properties": {
            "path": {"type": "string"}, "content": {"type": "string"}},
            "required": ["path", "content"]}}},
    {"type": "function", "function": {
        "name": "edit_file", "description": "Replace one unique exact snippet in a file.",
        "parameters": {"type": "object", "properties": {
            "path": {"type": "string"}, "old_text": {"type": "string"},
            "new_text": {"type": "string"}},
            "required": ["path", "old_text", "new_text"]}}},
    {"type": "function", "function": {
        "name": "list_dir", "description": "List a workspace directory, recursively to depth.",
        "parameters": {"type": "object", "properties": {
            "path": {"type": "string"}, "depth": {"type": "integer"}},
            "required": ["path"]}}},
    {"type": "function", "function": {
        "name": "search", "description": "Regex search workspace text files; returns file:line hits.",
        "parameters": {"type": "object", "properties": {
            "pattern": {"type": "string"}, "path": {"type": "string"}},
            "required": ["pattern"]}}},
    {"type": "function", "function": {
        "name": "run_command", "description": "Run a shell command in the workspace root and return exit code, stdout, stderr.",
        "parameters": {"type": "object", "properties": {
            "command": {"type": "string"}, "timeout": {"type": "integer"}},
            "required": ["command"]}}},
]

# ----------------------------------------------------------------- client ---


class LMStudioClient:
    def __init__(self, base_url):
        self.base_url = base_url.rstrip("/")

    def _post(self, payload, stream=False):
        req = urllib.request.Request(
            f"{self.base_url}/chat/completions",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Content-Type": "application/json", "Accept": "text/event-stream" if stream else "application/json"},
        )
        return urllib.request.urlopen(req, timeout=600)

    def models(self):
        with urllib.request.urlopen(f"{self.base_url}/models", timeout=10) as r:
            return json.loads(r.read()).get("data", [])

    def chat_stream(self, model, messages, tools):
        """Yield ('content', text) and finally ('done', assistant_message)."""
        payload = {"model": model, "messages": messages, "stream": True}
        if tools:
            payload["tools"] = tools
            payload["tool_choice"] = "auto"
        saw_done = False
        with self._post(payload, stream=True) as resp:
            content_parts = []
            tool_calls = {}  # index -> {id, name, arguments}
            for raw in resp:
                line = raw.decode("utf-8", errors="replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    saw_done = True
                    break
                try:
                    evt = json.loads(data)
                except json.JSONDecodeError:
                    continue
                for choice in evt.get("choices", []):
                    if choice.get("finish_reason"):
                        saw_done = True
                    delta = choice.get("delta") or {}
                    reason = delta.get("reasoning_content") or delta.get("reasoning")
                    if reason:
                        yield ("thinking", reason)
                    piece = delta.get("content")
                    if piece:
                        content_parts.append(piece)
                        yield ("content", piece)
                    for tc in delta.get("tool_calls") or []:
                        idx = tc.get("index")
                        if idx is None:
                            idx = 0
                        slot = tool_calls.setdefault(idx, {"id": "", "name": "", "arguments": ""})
                        if tc.get("id"):
                            slot["id"] += tc["id"]  # servers may fragment ids
                        fn = tc.get("function") or {}
                        if fn.get("name"):
                            slot["name"] += fn["name"]
                        if fn.get("arguments"):
                            slot["arguments"] += fn["arguments"]
        msg = {"role": "assistant", "content": "".join(content_parts) or None}
        if tool_calls:
            msg["tool_calls"] = [
                {"id": tool_calls[i]["id"] or f"call_{i}",
                 "type": "function",
                 "function": {"name": tool_calls[i]["name"],
                              "arguments": tool_calls[i]["arguments"] or "{}"}}
                for i in sorted(tool_calls)
            ]
        yield ("done", msg)
        # A server that dies mid-stream just ends the body: without this the
        # partial text would be indistinguishable from a finished answer.
        yield ("complete", saw_done)


# ------------------------------------------------------------ input UX -----

COMMANDS = ("/help", "/clear", "/undo", "/paste", "/model", "/thinking",
            "/tools",
            "/jobs", "/exit")

# Rendered as an aligned list by /help: command, then its description.
HELP_ROWS = (
    ("/clear", "start over with a fresh conversation"),
    ("/undo", "drop the last exchange from context"),
    ("/paste", "multi-line block; finish with a lone '.'"),
    ("/model", "[n] list, pick by number or id"),
    ("/thinking", "show or hide model reasoning"),
    ("/tools", "show or hide tool calls (hidden by default)"),
    ("/jobs", "dispatcher queue: running, queued, finished"),
    ("/exit", "end the chat"),
    ("@mobile", "stop this session (toggle off)"),
)


def quit_screen_session():
    """Quit the enclosing screen session, if any (used by @mobile)."""
    sty = os.environ.get("STY", "")
    pid = sty.split(".", 1)[0]
    if not pid.isdigit():
        return
    try:
        subprocess.run(["screen", "-S", pid, "-X", "quit"],
                       capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        pass


def setup_readline(root):
    """Enable arrow-key history and Tab completion for slash commands."""
    try:
        import readline
    except ImportError:
        return
    h = hashlib.sha1(os.path.realpath(root).encode()).hexdigest()[:12]
    hist_path = os.path.join(tempfile.gettempdir(), f"wsk-history-{h}")
    try:
        readline.read_history_file(hist_path)
    except OSError:
        pass

    def completer(text, state):
        if text.startswith("/"):
            pool = COMMANDS
        elif text.startswith("@"):
            pool = ("@mobile",)
        else:
            return None
        matches = [c for c in pool if c.startswith(text)]
        return matches[state] if state < len(matches) else None

    readline.set_completer(completer)
    # macOS system Python links libedit, which uses different bind syntax.
    if "libedit" in (getattr(readline, "__doc__", "") or "").lower():
        try:
            readline.parse_and_bind("bind ^I rl_complete")
        except Exception:
            pass
    else:
        try:
            readline.parse_and_bind("tab: complete")
        except Exception:
            pass

    def save():
        try:
            readline.write_history_file(hist_path)
        except OSError:
            pass

    atexit.register(save)


# ------------------------------------------------------- single instance ---


WSK_HOME = os.path.expanduser("~/.wsk")


def _private_dir():
    """Create ~/.wsk as 0700 and return it (lock/config live here).

    A private directory beats a predictable /tmp path, which a co-tenant
    account could pre-seed with a symlink pointing at a sensitive file.
    """
    os.makedirs(WSK_HOME, mode=0o700, exist_ok=True)
    try:
        os.chmod(WSK_HOME, 0o700)  # fix modes if the dir already existed
    except OSError:
        pass
    return WSK_HOME


def _lock_file(root=None):
    """Single system-wide lock: one mobile session at a time, no exceptions."""
    return os.path.join(_private_dir(), "wsk-mobile.lock")


_lock_fh = None  # held open for the process lifetime; OS releases on exit/crash


def acquire_single_instance_lock(root=None):
    """Enforce exactly one interactive wsk system-wide (no exceptions).

    Uses flock: atomic, no TOCTOU race, and immune to stale-PID false
    lockouts because the kernel drops the lock when the process dies.
    """
    global _lock_fh
    path = _lock_file()
    fh = open(path, "a+")
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.close()
        sys.exit(
            "error: a mobile session is already running.\n"
            "Only one is allowed. Attach to it instead of starting another:\n"
            f"  screen -r {SCREEN_NAME}")
    fh.seek(0)
    fh.truncate()
    fh.write(str(os.getpid()))
    fh.flush()
    _lock_fh = fh


def chat_is_running(root=None):
    """True if a live interactive wsk holds the (global) lock."""
    try:
        with open(_lock_file()) as fh:
            try:
                fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                return True  # held by a live process
            return False     # we just acquired it -> nobody is running
    except FileNotFoundError:
        return False


# ------------------------------------------------------- session control ---

def _state_file():
    return os.path.join(_private_dir(), "mobile-session.json")


def _start_error_file():
    return os.path.join(_private_dir(), "mobile-start-error.txt")


def _clear_start_error():
    try:
        os.remove(_start_error_file())
    except OSError:
        pass


def _write_start_error(message):
    """Record why the detached chat failed so --start can report it."""
    try:
        path = _start_error_file()
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(str(message).strip() + "\n")
        os.chmod(path, 0o600)
    except OSError:
        pass


def _read_start_error():
    try:
        with open(_start_error_file(), encoding="utf-8") as fh:
            return fh.read().strip()
    except OSError:
        return ""


def _start_failure_reason(fallback="chat did not take the lock"):
    """One-line reason for a failed start, preferring the child's own error."""
    detail = " ".join(line.strip() for line in _read_start_error().splitlines()
                      if line.strip())
    if detail.lower().startswith("error:"):
        detail = detail[6:].strip()
    return detail or fallback


def _locked_pid():
    """PID recorded in the lock file, or 0 when there is none."""
    try:
        with open(_lock_file(), encoding="utf-8") as fh:
            return int(fh.read().strip() or 0)
    except (OSError, ValueError):
        return 0


def _pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _pid_is_wsk(pid):
    """Guard: never signal a stale PID that now belongs to something else."""
    if not _pid_alive(pid):
        return False
    return "wsk.py" in _capture(["ps", "-p", str(pid), "-o", "command="])


def _screen_windows():
    """Full screen names ("<pid>.<session>") for every wsk-mobile window."""
    out = _capture(["screen", "-ls"])
    return re.findall(r"\d+\." + re.escape(SCREEN_NAME), out)


def _session_meta():
    try:
        with open(_state_file(), encoding="utf-8") as fh:
            meta = json.load(fh)
        return meta if isinstance(meta, dict) else {}
    except (OSError, ValueError):
        return {}


def _ssh_attach():
    try:
        host = socket.gethostname()
    except OSError:
        host = "localhost"
    return f"ssh {getpass.getuser()}@{host} -t screen -r {SCREEN_NAME}"


def session_state():
    """Machine-readable view of the one mobile session (JSON-safe)."""
    running = chat_is_running()
    meta = _session_meta() if running else {}
    windows = _screen_windows()
    if not running:
        meta = {}
    return {
        "running": running,
        "pid": (_locked_pid() or None) if running else None,
        "screens": windows,
        "screen": SCREEN_NAME if windows else None,
        "workspace": meta.get("workspace"),
        "model": meta.get("model") or None,
        "since": meta.get("started"),
        "version": VERSION,
        "attach": f"screen -r {SCREEN_NAME}" if windows else None,
        "ssh": _ssh_attach(),
    }


def stop_session():
    """End the live process and every wsk-mobile screen; idempotent."""
    pid = _locked_pid()
    if _pid_is_wsk(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
        for _ in range(40):
            if not _pid_alive(pid):
                break
            time.sleep(0.1)
        if _pid_alive(pid):
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
    for name in _screen_windows():
        try:
            subprocess.run(["screen", "-S", name, "-X", "quit"],
                           capture_output=True, timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            pass
    try:
        os.remove(_state_file())
    except OSError:
        pass
    _clear_start_error()
    return session_state()


def start_session(root, model=None):
    """Start the single screen-hosted session; never start a second one."""
    state = session_state()
    if state["running"]:
        return dict(state, started=False, reason="already running")
    for name in state["screens"]:  # clear stale leftovers first
        try:
            subprocess.run(["screen", "-S", name, "-X", "quit"],
                           capture_output=True, timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            pass
    _clear_start_error()
    launcher = os.path.join(_private_dir(), "launch.sh")
    argv = [sys.executable, "-B", os.path.abspath(__file__), "--dir", root]
    if model:
        argv += ["--model", model]
    try:
        with open(launcher, "w", encoding="utf-8") as fh:
            fh.write("#!/bin/sh\nexec "
                     + " ".join(shlex.quote(a) for a in argv) + "\n")
        os.chmod(launcher, 0o700)
    except OSError as e:
        return dict(state, started=False, reason=f"cannot write launcher: {e}")
    try:
        r = subprocess.run(["screen", "-dmS", SCREEN_NAME, "/bin/sh", launcher],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as e:
        return dict(state, started=False, reason=f"screen failed: {e}")
    if r.returncode != 0:
        return dict(state, started=False,
                    reason=(r.stderr or r.stdout or "screen exited").strip())
    # A phone that reports its size resizes the window on attach; pin a
    # comfortable landscape width so a detached session is readable before
    # the first client attaches.
    try:
        subprocess.run(["screen", "-S", SCREEN_NAME, "-X", "width",
                        str(LANDSCAPE_COLS)],
                       capture_output=True, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        pass
    deadline = time.time() + 6
    while time.time() < deadline and not chat_is_running():
        # The child records its own startup error before exiting; stop waiting
        # as soon as it does so the real cause is reported immediately.
        if _read_start_error():
            break
        time.sleep(0.15)
    current = session_state()
    if not current["running"]:
        return dict(current, started=False, reason=_start_failure_reason())
    _clear_start_error()
    try:
        with open(_state_file(), "w", encoding="utf-8") as fh:
            json.dump({"pid": current["pid"],
                       "workspace": os.path.realpath(root),
                       "model": model or "",
                       "started": stamp()}, fh)
        os.chmod(_state_file(), 0o600)
    except OSError:
        pass
    return dict(session_state(), started=True)


# ------------------------------------------------------------------- agent ---


def system_prompt(ws_root):
    return (
        "You are a concise, capable workspace assistant running in a terminal. "
        f"Your working directory is {ws_root}. Use the provided tools to read and "
        "modify files, search code, and run shell commands instead of guessing. "
        "Prefer relative paths. Keep answers short; show code only when useful. "
        "Reply in plain text only (no markdown, tables, or emoji). The display "
        "is a phone in landscape, so keep lines comfortably short; you are "
        "authorized to use dense, compact technical terminology and "
        "abbreviations to keep reports brief. When a task is done, say so plainly."
    )


def confirm_shell(style, cmd):
    """Ask before a shell command; returns 'yes', 'no', or 'always'."""
    print(style.bold(style.amber(wrap_plain(
        f"run command? {shlex.quote(cmd)}", current_width(), indent="  "))))
    ans = input("  [y]es / [n]o / [a]lways > ").strip().lower()
    if ans in ("y", "yes"):
        return "yes"
    if ans in ("a", "always"):
        return "always"
    return "no"


def _preview(text, limit=None):  # fits width incl the '    -> ' indent
    limit = limit or max(20, current_width() - 10)
    line = next((ln.strip() for ln in ascii_plain(text).splitlines()
                 if len(ln.strip()) >= 3), "")
    return (line[:limit - 3] + "...") if len(line) > limit else line


MAX_TOOL_ROUNDS = 20

# Ceiling on what each tool leaves in the conversation. Display can be longer;
# the history is resent on every round, so it is capped per tool. Large reads
# are paged with start_line instead of being resent verbatim.
TOOL_RESULT_CAPS = {"read_file": 12_000, "run_command": 10_000,
                    "search": 8_000, "list_dir": 8_000}
DEFAULT_RESULT_CAP = 12_000

# Total conversation ceiling (~33k tokens at 3.6 chars/token), enforced after
# the per-message pass so long sessions cannot creep past it.
CONTEXT_CHAR_BUDGET = 120_000


def _prune_context(messages, keep_recent=24):
    """Shrink old tool results so long sessions stay within context limits."""
    if len(messages) <= keep_recent + 1:
        return
    for m in messages[1:-keep_recent]:
        if m.get("role") == "tool" and len(str(m.get("content", ""))) > 400:
            m["content"] = "[older tool result trimmed to save context]"


def _enforce_budget(messages, budget=CONTEXT_CHAR_BUDGET, keep_recent=8):
    """Hard ceiling on total conversation size.

    The per-tool caps bound one result; this bounds the sum, so a long session
    cannot creep past the budget however many messages it accumulates. Only
    older tool results are spared nothing: the prompt, recent turns and the
    assistant's replies always survive.
    """
    def total():
        return sum(len(str(m.get("content") or "")) for m in messages)

    if total() <= budget:
        return
    for m in messages[1:-keep_recent]:
        if m.get("role") != "tool":
            continue
        if len(str(m.get("content") or "")) > 200:
            m["content"] = "[older tool result trimmed to save context]"
            if total() <= budget:
                return


def run_turn(client, model, ws, messages, style, session, show_meta=True):
    """One user turn; ends with the status trailer. Returns elapsed seconds."""
    started = time.time()
    elapsed = 0.0
    try:
        _run_turn_steps(client, model, ws, messages, style, session, show_meta)
    finally:
        elapsed = time.time() - started
        if show_meta:
            rule(style)  # close the exchange before the status trailer
        print_trailer(style, model, ws.root, elapsed)
    return elapsed


def _run_turn_steps(client, model, ws, messages, style, session, show_meta):
    """Stream, execute tool calls, repeat until the final answer.

    `session` is a mutable dict; `auto_yes` in it can be upgraded to True by
    answering 'always' at a shell confirmation.
    """
    started = time.time()
    rounds = 0
    while True:
        _prune_context(messages)
        _enforce_budget(messages)
        renderer = PlainRenderer(style)
        thinking = ThinkingStream(style)
        think_open = False
        try:
            final = None
            complete = False
            for kind, payload in client.chat_stream(model, messages, TOOL_DEFS):
                if kind == "content":
                    if think_open:
                        sys.stdout.write(thinking.flush())
                        print(style.magenta("--- end thought ---"))
                        think_open = False
                    sys.stdout.write(renderer.feed(payload))
                    sys.stdout.flush()
                elif kind == "thinking":
                    if session.get("show_thinking"):
                        if not think_open:
                            print(style.magenta("--- thought ---"))
                            think_open = True
                        sys.stdout.write(thinking.feed(payload))
                        sys.stdout.flush()
                elif kind == "complete":
                    complete = payload
                else:
                    final = payload
            if think_open:
                sys.stdout.write(thinking.flush())
                print(style.magenta("--- end thought ---"))
            sys.stdout.write(renderer.flush())
        except KeyboardInterrupt:
            if think_open:
                sys.stdout.write(thinking.flush())
            sys.stdout.write(renderer.flush())
            print(style.yellow(f"interrupted after {time.time() - started:.1f}s"))
            return
        except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
            # URLError covers connect/DNS failures; OSError and HTTPException
            # cover a server that drops the connection while the body streams
            # (RemoteDisconnected, IncompleteRead, timeouts).
            if think_open:
                sys.stdout.write(thinking.flush())
            sys.stdout.write(renderer.flush())
            print(style.red(wrap_plain(f"error: {e}", current_width(), indent="  ")))
            return
        if final is None:
            print(style.yellow("response ended early - no final message"))
            return
        if not complete:
            # Do not keep a half answer (or half a tool call) in context.
            print(style.yellow("response cut off - the server closed the stream"))
            return
        messages.append(final)
        calls = final.get("tool_calls") or []
        if not calls:
            if show_meta and style.bell:
                sys.stdout.write("\a")
                sys.stdout.flush()
            return
        rounds += 1
        if rounds > MAX_TOOL_ROUNDS:
            print(style.yellow(f"stopped after {MAX_TOOL_ROUNDS} tool rounds (loop guard)"))
            return
        for pos, call in enumerate(calls):
            name = call["function"]["name"]
            try:
                args = json.loads(call["function"]["arguments"] or "{}")
            except json.JSONDecodeError as e:
                # let the model see its own malformed payload and self-correct
                messages.append({
                    "role": "tool", "tool_call_id": call["id"],
                    "content": (f"error: invalid JSON arguments ({e}); raw: "
                                f"{call['function']['arguments'][:200]!r}")})
                continue
            label = args.get("path") or args.get("pattern") or args.get("command") or ""
            if session.get("show_tools"):
                print(style.amber_dim(wrap_plain(f"tool: {name} {label}",
                                                  current_width(), indent="  ")))
            try:
                if name == "run_command" and not session.get("auto_yes"):
                    mode = confirm_shell(style, str(args.get("command", "")))
                    if mode == "always":
                        session["auto_yes"] = True
                        print(style.amber_dim("commands auto-approved for this session"))
                    result = (ws.tool_run_command(args) if mode != "no"
                              else "error: user denied this command")
                else:
                    handler = getattr(ws, f"tool_{name}", None)
                    result = (handler(args) if callable(handler)
                              else f"error: unknown tool {name}")
            except KeyboardInterrupt:
                # Every tool_call needs a matching response or later requests
                # fail; cancel this and all pending calls, then stop cleanly.
                print(style.yellow("interrupted - cancelling pending tool calls"))
                for remaining in calls[pos:]:
                    messages.append({"role": "tool", "tool_call_id": remaining["id"],
                                     "content": "error: cancelled by user"})
                return
            except Exception as e:  # keep the session alive on tool failures
                result = f"error: {type(e).__name__}: {e}"
            if show_meta and session.get("show_tools"):
                preview = _preview(result)
                if preview:
                    print(style.amber_dim(wrap_plain(f"-> {preview}",
                                                      current_width(), indent="    ")))
            messages.append({"role": "tool", "tool_call_id": call["id"],
                             "content": truncate(
                                 str(result),
                                 TOOL_RESULT_CAPS.get(name, DEFAULT_RESULT_CAP))})


def chat_model_ids(client):
    """Chat-capable model ids in server order (embeddings filtered out)."""
    models = client.models()
    ids = [m.get("id") for m in models if m.get("id")]
    chat_ids = [i for i in ids if "embed" not in i.lower()]
    if not chat_ids:
        sys.exit("error: no chat models exposed by the server; load one first (lms ls / lms load)")
    return chat_ids


def pick_model(client, preferred, strict=True):
    """Resolve a model id. `strict` fails on a miss (explicit --model);
    otherwise a stale saved choice falls back instead of blocking startup."""
    ids = chat_model_ids(client)
    if preferred:
        match = next((i for i in ids if i == preferred or i.endswith("/" + preferred)), None)
        if match is not None:
            return match
        if strict:
            sys.exit(f"error: model {preferred!r} not found. Available:\n  " + "\n  ".join(ids))
        return DEFAULT_MODEL if DEFAULT_MODEL in ids else ids[0]
    if DEFAULT_MODEL in ids:
        return DEFAULT_MODEL
    return ids[0]


def main():
    ap = argparse.ArgumentParser(description="Workspace chat over LM Studio's local server")
    ap.add_argument("--dir", default=os.environ.get("WSK_DIR") or os.getcwd(),
                    help="workspace root (default: $WSK_DIR or cwd)")
    ap.add_argument("--model", default=os.environ.get("WSK_MODEL"),
                    help="model id (default: $WSK_MODEL, else first chat model on the server)")
    ap.add_argument("--base-url", default=os.environ.get("LM_STUDIO_BASE_URL", "http://127.0.0.1:1234/v1"),
                    help="OpenAI-compatible base URL (default: %(default)s)")
    ap.add_argument("--yes", action="store_true", help="do not ask before running shell commands")
    ap.add_argument("--once", metavar="PROMPT", help="send a single prompt, print the reply, exit")
    ap.add_argument("--no-color", action="store_true")
    ap.add_argument("--thinking", action="store_true",
                    help="show model reasoning (off by default)")
    ap.add_argument("--tools", action="store_true",
                    help="show tool calls (hidden by default; /tools toggles)")
    # Session control: no terminal, no model server, JSON out. The app and the
    # skill both drive the one session through these instead of re-implementing
    # the lock, kill and screen logic.
    ap.add_argument("--state", action="store_true",
                    help="print the mobile session state as JSON and exit")
    ap.add_argument("--start", action="store_true",
                    help="start the mobile session in screen and exit")
    ap.add_argument("--stop", action="store_true",
                    help="stop the mobile session and exit")
    args = ap.parse_args()

    style = Style(sys.stdout.isatty() and not args.no_color)
    root = os.path.realpath(args.dir)
    if not os.path.isdir(root):
        sys.exit(f"error: not a directory: {root}")

    if args.state:
        print(json.dumps(session_state()))
        return
    if args.stop:
        print(json.dumps(stop_session()))
        return
    if args.start:
        print(json.dumps(start_session(root, args.model)))
        return

    ws = Workspace(root)
    client = LMStudioClient(args.base_url)

    if not args.once:
        _clear_start_error()
    try:
        saved = load_workspace_model(root)
        # An explicit --model must fail loudly; a saved choice that has since
        # been unloaded falls back so the chat still starts.
        model = pick_model(client, args.model or saved, strict=bool(args.model))
        if saved and model != saved and not args.model:
            print(style.amber_dim(f"  saved model {saved} is unavailable; using {model}"))
        if args.model:
            save_workspace_model(root, model)

        if args.once:
            # One-shot mode is ephemeral; the single-instance lock only guards
            # long-lived interactive sessions.
            messages = [{"role": "system", "content": system_prompt(root)},
                        {"role": "user", "content": args.once}]
            run_turn(client, model, ws, messages, style,
                     {"auto_yes": args.yes, "show_thinking": args.thinking,
                      "show_tools": args.tools}, show_meta=False)
            return

        session = {"auto_yes": args.yes, "show_thinking": args.thinking,
                   "show_tools": args.tools}
        acquire_single_instance_lock(root)
        setup_readline(root)
    except SystemExit as e:
        if not args.once and isinstance(e.code, str):
            _write_start_error(e.code)
        raise
    except urllib.error.URLError as e:
        message = (f"error: cannot reach LM Studio server at {args.base_url} ({e}).\n"
                   "Start it with: lms server start")
        if not args.once:
            _write_start_error(message)
        sys.exit(message)

    items = [("sys", short_system_name()),
             ("bion", lmstudio_version()),
             ("mod", model_abbrev(model)),
             ("ws", workspace_label(root))]
    items += resource_pairs(root)
    w = current_width()
    inner = max(w - 4, 16)
    # Version stays visible but tucked to the right edge, out of the way.
    title, tag = "workspace chat", f"v{VERSION}"
    if w < 44:
        # Phone / narrow split: one line of state, one line of hints. Both are
        # width-bounded here; the fixed 28-column hint used to wrap at 24.
        head = ascii_plain(f"{workspace_label(root)} / {model_abbrev(model, 14)}")
        print(style.amber(head[:w]))
        print(style.amber_dim(wrap_plain("/help  /jobs  /model  Ctrl-C", w)))
    else:
        head = [title + " " * max(1, inner - len(title) - len(tag)) + tag]
        head += grid_lines(items, inner)
        head += wrap_plain("type a message; /jobs for queue; /help for commands",
                           max(w - 4, 16)).splitlines()
        boxed(style, head)
    messages = [{"role": "system", "content": system_prompt(root)}]
    while True:
        try:
            # Amber time is printed as static text; the readline prompt stays
            # plain so libedit's cursor math (backspace over wraps) is exact.
            # The trailer already reports elapsed time; repeating it in the
            # prompt cost a third of a 30-column line.
            print()
            badge = job_badge(job_summary(root))
            if badge:
                print(style.amber(badge), end="", flush=True)
            print(style.amber(time.strftime("%H:%M:%S")), end=" ", flush=True)
            user = input("> ")
            while user.rstrip().endswith("\\"):
                user = user.rstrip()[:-1]
                try:
                    user += "\n" + input("   ... > ")
                except KeyboardInterrupt:
                    print(style.yellow("\n^c - line discarded"))
                    user = ""
                    break
            user = user.strip()
        except (EOFError, KeyboardInterrupt):
            print(style.amber_dim("\n  session closed"))
            return
        if not user:
            continue
        if user.lower() == "@mobile":
            # Typed inside the chat: the session is running, so toggle it off
            # by leaving wsk and closing its enclosing screen session.
            print(style.amber_dim("mobile session stopped"))
            quit_screen_session()
            return
        if user.startswith("/"):
            cmd, _, rest = user.partition(" ")
            rest = rest.strip()
            if cmd in ("/exit", "/quit"):
                print(style.amber_dim("  session closed"))
                return
            elif cmd == "/clear":
                messages[:] = [{"role": "system", "content": system_prompt(root)}]
                print(style.amber_dim("conversation cleared"))
            elif cmd == "/undo":
                idx = max((i for i, m in enumerate(messages)
                           if m.get("role") == "user"), default=None)
                if idx is None:
                    print(style.amber_dim("  nothing to undo"))
                else:
                    del messages[idx:]
                    print(style.amber_dim(wrap_plain(
                        "removed last exchange (file changes not reverted)")))
            elif cmd == "/paste":
                print(style.amber_dim("paste mode: type a lone '.' to finish"))
                lines = []
                try:
                    while True:
                        ln = input("   ... > ")
                        if ln.strip() == ".":
                            break
                        lines.append(ln)
                except (EOFError, KeyboardInterrupt):
                    print(style.amber_dim("\n^c - paste discarded"))
                    continue
                text = "\n".join(lines).strip()
                if not text:
                    print(style.amber_dim("empty block - nothing sent"))
                    continue
                messages.append({"role": "user", "content": text})
                print(style.bold(style.amber("agent>")))
                run_turn(client, model, ws, messages, style, session)
            elif cmd == "/model":
                try:
                    ids = chat_model_ids(client)
                    if rest:
                        if rest.isdigit():
                            n = int(rest)
                            if not 1 <= n <= len(ids):
                                print(style.red(wrap_plain(
                                    f"error: pick a number 1-{len(ids)}")))
                                continue
                            model = ids[n - 1]
                        else:
                            model = pick_model(client, rest)
                        save_workspace_model(root, model)
                        boxed(style, [f"switched to {model_abbrev(model)} (saved)"])
                    else:
                        inner = max(current_width() - 4, 16)
                        rows = ["models (* = current):"]
                        for i, mid in enumerate(ids, 1):
                            mark = "*" if mid == model else " "
                            pre = f"{i:>2} {mark} "
                            parts = wrap_plain(mid, max(inner - len(pre), 10)
                                               ).splitlines()
                            rows.append(pre + parts[0])
                            rows += [" " * len(pre) + p for p in parts[1:]]
                        boxed(style, rows)
                except SystemExit as e:
                    print(style.red(wrap_plain(f"error: {e}")))
                except urllib.error.URLError as e:
                    print(style.red(wrap_plain(f"error: server unreachable: {e}")))
            elif cmd == "/tools":
                session["show_tools"] = not session.get("show_tools")
                print(style.amber_dim("tool calls "
                                      + ("on" if session["show_tools"] else "off")))
            elif cmd == "/thinking":
                session["show_thinking"] = not session.get("show_thinking")
                print(style.amber_dim("thinking display "
                                      + ("on" if session["show_thinking"] else "off")))
            elif cmd == "/jobs":
                print_jobs(style, root)
                continue
            elif cmd == "/help":
                wrap_at = max(current_width() - 4, 16)
                lines = ["commands"]
                for name, desc in HELP_ROWS:
                    pre = "  " + name.ljust(10) + " "
                    parts = wrap_plain(desc, wrap_at - len(pre)).splitlines()
                    lines.append(pre + parts[0])
                    lines += [" " * len(pre) + p for p in parts[1:]]
                lines += wrap_plain(
                    "tips: up-arrow history; Tab completes; end a line with "
                    "a backslash to continue", wrap_at, indent="  ").splitlines()
                boxed(style, lines)
            else:
                print(style.amber_dim(wrap_plain(f"unknown command {cmd}; try /help")))
            continue
        messages.append({"role": "user", "content": user})
        print(style.bold(style.amber("agent>")))
        run_turn(client, model, ws, messages, style, session)


if __name__ == "__main__":
    main()