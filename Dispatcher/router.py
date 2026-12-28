#!/usr/bin/env python3
"""model-router: unified free/paid model routing with shared quota awareness.

Works for any workspace: all state lives inside this skill folder, so every
LmStudio session on every project shares one ledger, registry, task store,
reservation journal and evaluation log.

Providers:
  - gemini          Google Gemini API (free tier + paid tier via config.json key)
  - lmstudio-cloud  LM Studio cloud models (credit-based; policy: use freely)
  - lmstudio-local  Local/LM-Link models (free, unlimited)

Commands: list status call log cost optimize dispatch announce blacklist
          note-running refresh decision feedback quality compact

Exit codes:
  0 success | 1 request/IO failure | 2 quota refused
  3 task-store conflict (missing/invalid/duplicate) | 4 gated but billing unverified
  5 gated but no approving poll | 6 policy/registry unreadable
"""
import argparse
import atexit
import glob
import concurrent.futures
import tempfile
import fcntl
import hashlib
import ipaddress
import json
import os
import re
import shutil
import random
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

SKILL_DIR = os.path.dirname(os.path.abspath(__file__))
REGISTRY_PATH = os.path.join(SKILL_DIR, "registry.json")

# ------------------------------------------------------ provider contracts --
# One source of truth for provider wire quirks, shared with the Swift app
# (`Sources/CowcatAI/ProviderContracts.swift`). The JSON beside this script is
# authoritative; the embedded copy below keeps single-file fixture installs
# (tests and minimal skill copies that ship only router.py + registry.json)
# working. A parity test keeps the two identical.
PROVIDER_CONTRACTS_PATH = os.path.join(SKILL_DIR, "provider_contracts.json")
_EMBEDDED_PROVIDER_CONTRACTS = {
    "schema": 1,
    "truncated_finish_reasons": [
        "length", "max_tokens", "max_output_tokens", "max_token",
        "max_tokens_reached", "token_limit",
    ],
    "thinking_kwargs_providers": [
        "lmstudio-local", "lmstudio-cloud", "llamaswap",
    ],
    "open_net": {
        "max_completion_tokens_endpoints": ["groq", "cerebras"],
        "tool_feature_keys": [
            "tools", "tool_choice", "function_calling", "tool_calling",
        ],
        "json_feature_keys": [
            "json_mode", "structured_outputs", "structured_output",
            "response_format",
        ],
    },
    "copilot": {
        "max_completion_tokens": {
            "contains": ["gpt"],
            "bare_prefixes": ["o1", "o3", "o4"],
        },
        "chat_stream": {
            "stream_options": True,
            "reasoning_effort": {
                "catalog_capability": True,
                "fallback_bare_prefixes": ["o1", "o3", "o4", "codex"],
                "fallback_contains": ["gpt-5", "gpt-6"],
            },
        },
    },
    "lmstudio": {
        "chat_stream": {
            "stream_options": True,
            "reasoning_effort": True,
        },
    },
}


def _load_provider_contracts():
    try:
        with open(PROVIDER_CONTRACTS_PATH, encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return json.loads(json.dumps(_EMBEDDED_PROVIDER_CONTRACTS))


PROVIDER_CONTRACTS = _load_provider_contracts()


def provider_contract(*path, default=None):
    """Read a nested provider-contract value, falling back to the embedded copy."""
    def walk(root):
        node = root
        for key in path:
            if not isinstance(node, dict) or key not in node:
                raise KeyError(key)
            node = node[key]
        return node

    for root in (PROVIDER_CONTRACTS, _EMBEDDED_PROVIDER_CONTRACTS):
        try:
            return walk(root)
        except KeyError:
            continue
    return default


def _contract_list(path):
    value = provider_contract(*path, default=[])
    if isinstance(value, (list, tuple, set)):
        return [str(item) for item in value]
    return []


_TRUNCATED_FINISH_REASONS = {
    item.strip().lower()
    for item in _contract_list(("truncated_finish_reasons",)) if item.strip()
}
_THINKING_KWARGS_PROVIDERS = set(
    _contract_list(("thinking_kwargs_providers",)))
_OPEN_NET_TOOL_FEATURES = set(
    _contract_list(("open_net", "tool_feature_keys")))
_OPEN_NET_JSON_FEATURES = set(
    _contract_list(("open_net", "json_feature_keys")))
_OPEN_NET_MAX_COMPLETION_TOKEN_ENDPOINTS = {
    item.lower() for item in _contract_list(
        ("open_net", "max_completion_tokens_endpoints"))}


# Centralized authenticated HTTP: every key-bearing request goes through this
# no-redirect opener. urllib replays request headers (including Authorization)
# to a redirect target, which would leak a bearer/API key to another host.
class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Refuse redirects on key-bearing requests: urllib copies headers to the
    redirect target, which would forward a bearer token to another host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code,
                                     "redirect refused (%s)" % newurl,
                                     headers, fp)


_NO_REDIRECT_OPENER = urllib.request.build_opener(_NoRedirect)


def _http_open(req, timeout):
    """Open a key-bearing request without following redirects.

    Reads the module global at call time so tests can monkeypatch
    `router._NO_REDIRECT_OPENER` and assert nothing bypasses the safe opener."""
    return _NO_REDIRECT_OPENER.open(req, timeout=timeout)


# Secure, machine-local home for credentials and state. Never under Documents
# or iCloud: only this dispatcher's mutable state and the API keys live here.
COWCAT_AI_HOME = os.path.expanduser("~/.cowcat.ai")
APP_HOME = os.path.join(COWCAT_AI_HOME, "dispatcher")
# Legacy homes we migrate FROM once (never write to): the Application Support
# folder used before the relocate-to-home change, and its pre-rename form.
APP_SUPPORT_DIR = os.path.join(os.path.expanduser("~/Library/Application Support"))
PRE_MOVE_HOME = os.path.join(APP_SUPPORT_DIR, "cowcat.ai", "dispatcher")
PRE_RENAME_HOME = os.path.join(APP_SUPPORT_DIR, "BionicMetal", "dispatcher")
# Dot-home used by builds from before the identity rename. Spelled in pieces so
# the retired name never appears in the release tree.
PRE_RENAME_DOT_HOME = os.path.join(
    os.path.expanduser("~"), "." + "bell" + "ows", "dispatcher")


def _home_dir():
    """Where mutable state and secrets live.

    A checkout (and the test suite) keeps them beside the script, which is what
    people expect when hacking on it. Running from inside an .app bundle must
    not: bundle contents are replaced on upgrade, can be read-only, and must not
    hold an API key. There, state moves to Application Support - one canonical
    folder shared by every copy of the app - and the key is migrated once from
    the legacy skill copy or the pre-rename folder."""
    explicit = (os.environ.get("MODEL_ROUTER_HOME") or "").strip()
    if explicit:
        return os.path.expanduser(explicit)
    if ".app/Contents/" in SKILL_DIR:
        return APP_HOME
    return SKILL_DIR


HOME_DIR = _home_dir()
CONFIG_PATH = os.path.join(HOME_DIR, "config.json")
LEGACY_HOME = os.path.join(os.path.expanduser("~/.lmstudio/skills/model-router"))


def _migrate_legacy_home():
    """First run inside the app bundle: adopt the key and learned state that
    used to live next to the skill copy, so routing history is not lost."""
    if HOME_DIR == SKILL_DIR:
        return
    # Only a real app home owns the machine-wide app folders. A
    # MODEL_ROUTER_HOME override (or a test) must never move them.
    if os.path.abspath(HOME_DIR) == os.path.abspath(APP_HOME):
        # Adopt the key + state from the pre-relocate Application Support home
        # and its pre-rename form, in that order (canonical wins per file).
        _merge_legacy_app_home(old=PRE_MOVE_HOME, new=APP_HOME)
        _merge_legacy_app_home(old=PRE_RENAME_HOME, new=APP_HOME)
        _merge_legacy_dot_home(old=PRE_RENAME_DOT_HOME, new=APP_HOME)
        _migrate_device_policy()
    try:
        os.makedirs(HOME_DIR, mode=0o700, exist_ok=True)
        if os.path.abspath(HOME_DIR) == os.path.abspath(APP_HOME):
            try:
                os.chmod(HOME_DIR, 0o700)  # older builds made it 0755
            except OSError:
                pass
        if os.path.isdir(LEGACY_HOME):
            # Adopt the API key left by a copy installed as a LmStudio skill.
            src = os.path.join(LEGACY_HOME, "config.json")
            # Only adopt on the very first run. Copying whenever the canonical
            # config lacks a key would resurrect a key the user just cleared.
            if os.path.isfile(src) and not os.path.exists(CONFIG_PATH):
                shutil.copy2(src, CONFIG_PATH)
                os.chmod(CONFIG_PATH, 0o600)
                # Retire the legacy copy: a later manual delete of the
                # canonical config must not resurrect a key the user cleared.
                try:
                    os.replace(src, src + ".imported")
                except OSError:
                    pass
            src_state = os.path.join(LEGACY_HOME, "state")
            if os.path.isdir(src_state) and not os.path.isdir(STATE_DIR):
                shutil.copytree(src_state, STATE_DIR, dirs_exist_ok=True)
    except OSError:
        pass
    # Leave a correctly-permissioned, empty config so the key has one obvious
    # home outside the bundle rather than being hunted for.
    try:
        if not os.path.exists(CONFIG_PATH):
            with open(CONFIG_PATH, "w", encoding="utf-8") as f:
                json.dump({"api_key": ""}, f, indent=2)
            os.chmod(CONFIG_PATH, 0o600)
    except OSError:
        pass


def _merge_legacy_app_home(old=None, new=None):
    """Adopt the pre-rename support folder (cowcat.ai -> cowcat.ai) once.

    The canonical folder always wins for a file that exists in both, so a fresh
    ledger can never shadow real history; files only the old folder has (queue
    jobs, bodies, learned state) are copied across. The old folder is archived
    with a timestamp rather than deleted, and its disappearance makes this
    one-shot. Returns a short note, or None when there was nothing to do."""
    old = old or PRE_RENAME_HOME
    new = new or APP_HOME
    if os.path.abspath(old) == os.path.abspath(new) or not os.path.isdir(old):
        return None
    try:
        os.makedirs(os.path.dirname(new), exist_ok=True)
        if not os.path.exists(new):
            os.replace(old, new)  # same volume: atomic
            return "moved %s -> %s" % (old, new)
        copied = 0
        for root, _dirs, files in os.walk(old):
            rel = os.path.relpath(root, old)
            dest_dir = new if rel == "." else os.path.join(new, rel)
            os.makedirs(dest_dir, exist_ok=True)
            for name in files:
                src = os.path.join(root, name)
                dst = os.path.join(dest_dir, name)
                if os.path.exists(dst):
                    continue
                shutil.copy2(src, dst)
                copied += 1
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        os.replace(old, "%s.merged-%s" % (old, stamp))
        return "merged %d file(s)" % copied
    except OSError:
        return None


def _merge_legacy_dot_home(old=None, new=None):
    """Adopt a retired dot-home from pre-rename builds once.

    Canonical files win, except an empty canonical config yields to a legacy
    config that actually holds a key. Files only the old home has (state, queue
    jobs) are copied across, then the old folder is removed so the retired name
    leaves no trace. Returns a short note, or None when there was nothing to do."""
    old = old or PRE_RENAME_DOT_HOME
    new = new or APP_HOME
    if os.path.abspath(old) == os.path.abspath(new) or not os.path.isdir(old):
        return None
    try:
        os.makedirs(new, mode=0o700, exist_ok=True)
        copied = 0
        for root, _dirs, files in os.walk(old):
            rel = os.path.relpath(root, old)
            dest_dir = new if rel == "." else os.path.join(new, rel)
            os.makedirs(dest_dir, exist_ok=True)
            for name in files:
                src = os.path.join(root, name)
                dst = os.path.join(dest_dir, name)
                if rel == "." and name == "config.json" and os.path.exists(dst):
                    cur = load_json(dst, {})
                    legacy = load_json(src, {})
                    if (isinstance(cur, dict)
                            and not str(cur.get("api_key") or "").strip()
                            and isinstance(legacy, dict)
                            and str(legacy.get("api_key") or "").strip()):
                        shutil.copy2(src, dst)
                        try:
                            os.chmod(dst, 0o600)
                        except OSError:
                            pass
                        copied += 1
                    continue
                if os.path.exists(dst):
                    continue
                shutil.copy2(src, dst)
                copied += 1
        shutil.rmtree(old, ignore_errors=True)
        return "merged %d file(s)" % copied
    except OSError:
        return None


# Machine-local device policy shared with the app. The env override exists for
# tests; production uses the same canonical folder as the app.
DEVICE_POLICY_PATH = (
    os.environ.get("COWCAT_AI_DEVICE_POLICY")
    or os.environ.get("BIONICMETAL_DEVICE_POLICY")
    or os.path.join(COWCAT_AI_HOME, "device-policy.json")
)


def _migrate_device_policy():
    """Adopt the old device policy (pre-rename / pre-relocate) so exclusions
    survive the move into ~/.cowcat.ai."""
    if os.environ.get("COWCAT_AI_DEVICE_POLICY") or os.environ.get("BIONICMETAL_DEVICE_POLICY"):
        return
    for old in (os.path.join(APP_SUPPORT_DIR, "cowcat.ai", "device-policy.json"),
               os.path.join(APP_SUPPORT_DIR, "BionicMetal", "device-policy.json")):
        if os.path.exists(old) and not os.path.exists(DEVICE_POLICY_PATH):
            try:
                os.makedirs(os.path.dirname(DEVICE_POLICY_PATH), exist_ok=True)
                shutil.move(old, DEVICE_POLICY_PATH)
            except OSError:
                pass
STATE_DIR = os.path.join(HOME_DIR, "state")
STATE_PATH = os.path.join(STATE_DIR, "usage.json")
RES_PATH = os.path.join(STATE_DIR, "reservations.json")
GEMINI_CACHE_PATH = os.path.join(STATE_DIR, "gemini_models.json")
RUNTIME_PATH = os.path.join(STATE_DIR, "runtime.json")
DISPATCH_LOG_PATH = os.path.join(STATE_DIR, "dispatch_log.json")
ACTIVITY_PATH = os.path.join(STATE_DIR, "activity.json")
TASKS_PATH = os.path.join(STATE_DIR, "tasks.json")
EVALS_PATH = os.path.join(STATE_DIR, "evals.json")
IDEM_PATH = os.path.join(STATE_DIR, "idempotency.json")
CACHE_DIR = os.path.join(STATE_DIR, "cache")
QUEUE_DIR = os.path.join(STATE_DIR, "queue")
QUEUE_JOBS_DIR = os.path.join(QUEUE_DIR, "jobs")
QUEUE_BODIES_DIR = os.path.join(QUEUE_DIR, "bodies")
QUEUE_LOCK_PATH = os.path.join(QUEUE_DIR, "runner.lock")
QUEUE_LOG_PATH = os.path.join(QUEUE_DIR, "runner.log")
QUEUE_INBOX_PATH = os.path.join(QUEUE_DIR, "inbox.json")
# Bounds for the derived completion hints and for the job ledger itself. Hints
# are convenience rows rebuilt from job records, so bounding them must never be
# silent: see _queue_inbox_trim. Job records are the audit trail and the durable
# delivery floor, so they are bounded by age and count rather than dropped
# eagerly (one stress day once produced 1296 records and 22 MB of bodies that
# nothing ever removed).
QUEUE_INBOX_LIMIT = 1000
QUEUE_INBOX_READ_LIMIT = 200
QUEUE_INBOX_ORPHAN_GRACE = 3600
QUEUE_RETENTION_DAYS = 14
QUEUE_RETENTION_MAX_JOBS = 2000
CIRCUIT_PATH = os.path.join(STATE_DIR, "circuits.json")
FITNESS_PATH = os.path.join(STATE_DIR, "fitness.json")
LOCK_PATH = os.path.join(STATE_DIR, ".lock")
PACIFIC = ZoneInfo("America/Los_Angeles")
API_BASE = "https://generativelanguage.googleapis.com/v1beta/models"
RES_STALE_SECONDS = 900  # pending reservations older than this become "unknown"
IDEM_PENDING_SECONDS = 900

# Default per-attempt timeout for a model call. Hosted providers answer or
# fail in seconds; a LAN/local model (LM Studio on This Mac or an LM Link
# device, llama-swap on a private host) can spend many minutes processing a
# large prompt and generating a long reply before returning. Its default is
# therefore much longer. An explicit --timeout always wins.
DEFAULT_TIMEOUT_HOSTED = 600
DEFAULT_TIMEOUT_LAN = 3600
# Upper bound for a per-job timeout (7 days). The app's Settings offer up to
# 24 h for slow local servers; the CLI accepts any explicit value up to this.
MAX_TIMEOUT_SECONDS = 604800
LAN_TIMEOUT_ENV = "COWCAT_AI_LAN_TIMEOUT"
LAN_PROVIDERS = ("lmstudio-local", "llamaswap")
LAN_MODEL_PREFIXES = ("local:", "llamaswap:")


def is_lan_model(model=None, provider=None, family=None):
    """True when a call is served by a LAN/local model, not a WAN provider."""
    for value in (provider, family):
        if isinstance(value, str) and value in LAN_PROVIDERS:
            return True
    return isinstance(model, str) and model.startswith(LAN_MODEL_PREFIXES)


def lan_timeout_override(environment=None):
    """Configured LAN/local default timeout in seconds, or None.

    The app exports COWCAT_AI_LAN_TIMEOUT from Settings -> Dispatcher ->
    LAN/local timeout so very slow local servers (big models on llama-swap)
    are not cut off at the 1 h default. Clamped to [60, MAX_TIMEOUT_SECONDS]."""
    env = os.environ if environment is None else environment
    raw = str(env.get(LAN_TIMEOUT_ENV) or "").strip()
    if not raw:
        return None
    try:
        value = int(float(raw))
    except ValueError:
        return None
    if value <= 0:
        return None
    return max(60, min(MAX_TIMEOUT_SECONDS, value))


def default_model_timeout(model=None, provider=None, family=None):
    """Default timeout in seconds for the model's serving location."""
    if is_lan_model(model, provider, family):
        return lan_timeout_override() or DEFAULT_TIMEOUT_LAN
    return DEFAULT_TIMEOUT_HOSTED


def resolve_model_timeout(explicit, model=None, provider=None, family=None):
    """Explicit --timeout wins (clamped to 10 s .. MAX_TIMEOUT_SECONDS);
    otherwise use the location-aware default."""
    if explicit is not None:
        return max(10, min(MAX_TIMEOUT_SECONDS, int(explicit)))
    return default_model_timeout(model, provider, family)

EXIT_OK = 0
EXIT_FAIL = 1
EXIT_QUOTA = 2
EXIT_TASK = 3
EXIT_BILLING = 4
EXIT_APPROVAL = 5
EXIT_POLICY = 6
EXIT_CONFLICT = 7

CORRUPT_PATHS = []
WARNINGS = []


def fail(code, kind, detail, **extra):
    """Uniform machine-readable error envelope on stderr, then exit."""
    payload = {"error": kind, "code": code, "detail": detail}
    if WARNINGS:
        payload["warnings"] = list(WARNINGS)
    payload.update(extra)
    print(json.dumps(payload), file=sys.stderr)
    raise SystemExit(code)


# ---------- io / locking ----------

def load_json(path, default):
    """Load JSON; quarantine corrupt files instead of silently overwriting them."""
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return default
    except (json.JSONDecodeError, UnicodeDecodeError):
        stamp = datetime.now(PACIFIC).strftime("%Y%m%d%H%M%S")
        q = "%s.corrupt-%s" % (path, stamp)
        try:
            os.replace(path, q)
            WARNINGS.append("WARNING: %s was corrupt; quarantined to %s and state reset"
                            % (os.path.basename(path), os.path.basename(q)))
        except OSError:
            pass
        CORRUPT_PATHS.append(path)
        return default
    except OSError as exc:
        # Permission denied, an I/O error, or a transient path failure must not
        # traceback every command that touches shared state.
        WARNINGS.append("WARNING: %s could not be read (%s); using empty state"
                        % (os.path.basename(path), exc))
        return default


# The import-time home migration reads existing config.json files, so it must
# run after load_json is defined (calling it at the top of the module raised
# NameError on machines that still had a retired dot-home to merge).
_migrate_legacy_home()


def _read_text_file(path, label="file"):
    """Read UTF-8 text, failing cleanly instead of raising a traceback."""
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except OSError as exc:
        fail(EXIT_FAIL, label, str(exc))
    except UnicodeDecodeError as exc:
        fail(EXIT_FAIL, label, "invalid UTF-8: %s" % exc)


def save_json(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.%d.tmp" % (path, os.getpid())
    # Create with 0600 from the first byte: open() leaves the temp file at the
    # process umask until fchmod runs, which is a readable window.
    fd = os.open(tmp, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        try:
            os.fchmod(f.fileno(), 0o600)  # repair files from older builds
        except OSError:
            pass
        json.dump(data, f, indent=2)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    # Commit the directory entry too: os.replace is atomic, but without a
    # directory fsync a power loss can leave the new name unlinked on APFS.
    try:
        dir_fd = os.open(os.path.dirname(path) or ".", os.O_RDONLY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError:
        pass


def load_registry_strict():
    """Registry is policy: refuse to guess if it is missing or corrupt."""
    try:
        with open(REGISTRY_PATH, "r", encoding="utf-8") as f:
            reg = json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        fail(EXIT_POLICY, "registry",
             "registry unreadable/corrupt at %s (%s); refusing to admit calls"
             % (REGISTRY_PATH, e))
    if not isinstance(reg, dict):
        fail(EXIT_POLICY, "registry", "registry.json has wrong root type; refusing to admit calls")
    reg = registry_with_local(reg)
    reg = registry_with_llamaswap(reg)
    reg = registry_with_discovery(reg)
    reg = registry_with_copilot(reg)
    # Link-device models are dropped when their peer is disconnected; a
    # connected peer is a relay model, classified with the cloud providers.
    return prune_inactive_link_models(reg)

def load_device_policy():
    """Machine-local device policy shared with the cowcat.ai app.

    Lenient by design: a missing or corrupt file yields {} so list/dispatch/
    capabilities never crash on it; registry defaults then apply unchanged."""
    try:
        with open(DEVICE_POLICY_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            return data
    except (OSError, ValueError):
        pass
    return {}


def excluded_devices(reg):
    """Exclusion rules merged from registry defaults and the local policy file.

    Each rule is {"identifier": str, "name_pattern": str}; empty fields never
    match. Registry entries are plain name patterns; local-policy entries carry
    both fields with the same snake_case schema as the app writes."""
    rules = []
    for h in (reg.get("policy") or {}).get("excluded_devices", []) or []:
        h = str(h).strip()
        if h:
            rules.append({"identifier": "", "name_pattern": h.lower()})
    for ex in load_device_policy().get("excluded_devices", []) or []:
        if not isinstance(ex, dict):
            continue
        ident = str(ex.get("identifier") or "").strip()
        pattern = str(ex.get("name_pattern") or "").strip().lower()
        if ident or pattern:
            rules.append({"identifier": ident, "name_pattern": pattern})
    return rules


def model_excluded(m, rules):
    """True when a local model matches any rule: identifiers match against the
    model ID (local IDs embed their device identifier segment); name patterns
    match case-insensitively against the device field and the model ID."""
    ident = str(m.get("name") or m.get("id") or "").lower()
    device = str(m.get("device") or "").lower()
    for rule in rules:
        rid = str(rule.get("identifier") or "").lower()
        if rid and rid in ident:
            return True
        pat = str(rule.get("name_pattern") or "")
        if pat and (pat in device or pat in ident):
            return True
    return False


# ---------- local inventory overlay ----------
# `lms ls` / `lms link status` are the truth for what can run on this Mac and
# its LM Link peers. Synced entries live in the dispatcher state directory and
# are merged into registry reads: the registry inside a signed app bundle must
# never be rewritten.
LOCAL_INVENTORY_PATH = os.path.join(STATE_DIR, "local_inventory.json")
DISCOVERY_OVERLAY_PATH = os.path.join(STATE_DIR, "discovery_overlay.json")
LINK_CLIENTS_PATH = os.path.join(STATE_DIR, "link_clients.json")
LINK_REFRESH_SECONDS = 60
_LOCAL_SYNC_AT = {"at": 0.0}
_LINK_CLIENTS = {"at": 0.0, "snapshot": None}
LLAMASWAP_INVENTORY_PATH = os.path.join(STATE_DIR, "llamaswap_inventory.json")
_LLAMASWAP_SYNC_AT = {"at": 0.0}
_LLAMASWAP_SYNC_LOCK = threading.Lock()


def link_clients(force=False, environment=None):
    """Elucidate the LM Link clients and refresh them on a TTL.

    Called once at process start (see main) so peers are known before any
    model choice, refreshed periodically by long-lived runners (the queue
    loop), and cleared at close (atexit) so a peer that has gone away can
    never linger as an "active" client into the next run."""
    now = time.time()
    cached = _LINK_CLIENTS.get("snapshot")
    if (not force and cached is not None
            and now - _LINK_CLIENTS["at"] < LINK_REFRESH_SECONDS):
        return cached
    # `lms` can take seconds when LM Studio is busy; startup elucidation must
    # not add that to every short CLI command.
    link = _run_lms_json(["link", "status", "--json"], environment,
                         timeout=4) or {}
    peers = {}
    for peer in link.get("peers") or []:
        if not isinstance(peer, dict):
            continue
        ident = peer.get("deviceIdentifier")
        if not ident:
            continue
        status = str(peer.get("status") or "").lower()
        peers[ident] = {
            "deviceName": peer.get("deviceName") or "linked device",
            "status": status or "unknown",
            "connected": status == "connected",
            "loadedModels": [m for m in (peer.get("loadedModels") or []) if m],
        }
    snapshot = {
        "generated": now_iso(),
        "deviceIdentifier": link.get("deviceIdentifier"),
        "deviceName": link.get("deviceName"),
        "preferredDeviceIdentifier": link.get("preferredDeviceIdentifier"),
        "issues": [i for i in (link.get("issues") or []) if i],
        "peers": peers,
        "active": sorted(k for k, v in peers.items() if v["connected"]),
    }
    _LINK_CLIENTS.update(at=now, snapshot=snapshot)
    try:
        save_json(LINK_CLIENTS_PATH, snapshot)
    except Exception:  # noqa: BLE001 - the snapshot is best-effort
        pass
    return snapshot


def _link_snapshot():
    return _LINK_CLIENTS.get("snapshot")


def active_device_ids():
    """Connected LM Link device ids, or None when never elucidated this run.

    None means "do not prune": a process that has not synced LM Link (and may
    not have the lms binary) keeps the historical registry view. The inventory
    fixture seam declares its own truth, so it also opts out of pruning."""
    if (os.environ.get("COWCAT_AI_LOCAL_INVENTORY_FIXTURE") or "").strip():
        return None
    snapshot = _link_snapshot()
    if snapshot is None:
        return None
    peers = snapshot.get("peers")
    active = snapshot.get("active")
    if not isinstance(active, list):
        return None

    # Normalize both live lms shapes (dict keyed by id, or list of peer rows).
    peer_rows = []
    if isinstance(peers, dict):
        peer_rows = [dict(v, deviceIdentifier=k) if isinstance(v, dict) else {}
                     for k, v in peers.items()]
    elif isinstance(peers, list):
        peer_rows = [p for p in peers if isinstance(p, dict)]

    if active:
        return set(active)

    # Empty peers are ambiguous: preserve registry history unless the snapshot
    # explicitly reports one or more disconnected peers.
    if not peer_rows:
        return None
    has_explicit_disconnect = any(
        str(p.get("status") or "").lower() in ("disconnected", "offline")
        or p.get("connected") is False
        for p in peer_rows
    )
    if not has_explicit_disconnect:
        return None
    return set()


def clear_link_clients():
    """Clear the active LM Link clients at close (memory + snapshot file)."""
    _LINK_CLIENTS.update(at=0.0, snapshot=None)
    try:
        if os.path.exists(LINK_CLIENTS_PATH):
            os.remove(LINK_CLIENTS_PATH)
    except OSError:
        pass


def registry_with_copilot(reg):
    """Merge the cached GitHub Copilot catalog as a first-class provider.

    The catalog is dynamic per GitHub account, so it is fetched by
    `probe-copilot` (free /models GET) and cached; reads never hit the network.
    """
    catalog = load_copilot_catalog()
    rows = catalog.get("models") if isinstance(catalog, dict) else None
    if not isinstance(rows, list) or not rows:
        return reg
    prov = reg.setdefault("copilot", {})
    if not isinstance(prov, dict):
        return reg
    models = []
    seen = set()
    for row in rows:
        entry = _copilot_registry_model(row) if isinstance(row, dict) else None
        if entry and entry["id"] not in seen:
            seen.add(entry["id"])
            models.append(entry)
    prov["models"] = models
    prov["note"] = "GitHub Copilot catalog from /models"
    return reg


def _run_lms_json(args, environment=None, timeout=15):
    lms = _lms_path(environment or os.environ)
    if not lms:
        return None
    try:
        proc = subprocess.run(
            [lms] + args, capture_output=True, text=True, timeout=timeout,
            env=dict(os.environ, **(environment or {})))
        if proc.returncode != 0:
            return None
        return json.loads(proc.stdout)
    except Exception:  # noqa: BLE001 - inventory is best-effort
        return None


def _device_names(link_status):
    names = {}
    if not isinstance(link_status, dict):
        return names
    for peer in link_status.get("peers") or []:
        if isinstance(peer, dict) and peer.get("deviceIdentifier"):
            names[peer["deviceIdentifier"]] = peer.get("deviceName") or "linked device"
    return names


def _params_billions(text):
    match = re.match(r"\s*([0-9]+(?:\.[0-9]+)?)\s*[bB]", str(text or ""))
    return float(match.group(1)) if match else None


def local_inventory_entries(rows, device_names, rules, active_devices=None):
    """Registry-shaped entries for every runnable model `lms ls` reports.

    When ``active_devices`` is given, rows whose LM Link peer is not currently
    connected are skipped: a disconnected peer cannot serve a model."""
    entries = []
    for row in rows or []:
        if not isinstance(row, dict) or row.get("type", "llm") != "llm":
            continue
        key = row.get("modelKey") or ""
        if not key:
            continue
        device = row.get("deviceIdentifier")
        if device and active_devices is not None and device not in active_devices:
            continue
        ident = ("local:%s:%s" % (device, key)) if device else ("local:%s" % key)
        entry = {
            "id": ident,
            "tier": "free",
            "family": "lmstudio-local",
            "context": int(row.get("maxContextLength") or 32768),
            "capabilities": {
                "text": True,
                # `lms ls --json` only reports fields it knows; an absent
                # field is unknown (None), not a measured False, so it stays
                # admissible for routing instead of locking the model out.
                "vision": (row.get("vision")
                           if isinstance(row.get("vision"), bool) else None),
                "tools": (row.get("trainedForToolUse")
                          if isinstance(row.get("trainedForToolUse"), bool)
                          else None),
                "json": None,
                "stream": True,
            },
            "capability_sources": {
                "vision": ("provider_metadata"
                           if isinstance(row.get("vision"), bool)
                           else "unknown"),
                "tools": ("provider_metadata"
                          if isinstance(row.get("trainedForToolUse"), bool)
                          else "unknown"),
                "json": "unknown",
            },
            "speed": "fast",
            "strengths": ["chat", "code", "reasoning",
                          "private" if not device else "research"],
            # A linked device may be relayed over the internet, so it is not a
            # LAN privacy domain and sensitive mode must refuse it.
            "privacy": "cloud" if device else "local",
            "max_concurrency": 1,
            "api_model": key,
            "path": row.get("path") or "",
        }
        if device:
            entry["device"] = device_names.get(device, "linked device")
            entry["device_id"] = device
        billions = _params_billions(row.get("paramsString"))
        if billions is not None and billions < 8:
            entry["capability_class"] = "lite"
        elif billions is not None and billions >= 30:
            entry["capability_class"] = "strong"
        else:
            entry["capability_class"] = "standard"
        if model_excluded(entry, rules):
            continue
        entries.append(entry)
    return sorted(entries, key=lambda e: e["id"])


def _inventory_hash(entries):
    payload = json.dumps([(e["id"], e.get("api_model")) for e in entries],
                         sort_keys=True)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


def sync_local_inventory(force=False, environment=None):
    """Refresh the overlay from `lms ls` + `lms link status`. Never raises."""
    env = environment or os.environ
    # Explicit fixture seam: tests declare the inventory they mean to be true and
    # must not have it overwritten by whatever this machine happens to have
    # installed.
    if (env.get("COWCAT_AI_LOCAL_INVENTORY_FIXTURE") or "").strip():
        return {"changed": False, "fixture": True}
    now = time.time()
    if not force and _LOCAL_SYNC_AT["at"] and now - _LOCAL_SYNC_AT["at"] < 30:
        return {"changed": False, "skipped": True}
    _LOCAL_SYNC_AT["at"] = now
    rows = _run_lms_json(["ls", "--json"], env)
    if rows is None:
        return {"changed": False, "available": False}
    snapshot = link_clients(force=True, environment=env)
    device_names = {ident: peer.get("deviceName") or "linked device"
                    for ident, peer in (snapshot.get("peers") or {}).items()}
    active = set(snapshot.get("active") or [])
    rules = load_device_policy().get("excluded_devices") or []
    entries = local_inventory_entries(rows, device_names, rules,
                                      active_devices=active)
    previous = load_json(LOCAL_INVENTORY_PATH, {})
    old_ids = {e.get("id") for e in previous.get("entries") or []}
    new_ids = {e["id"] for e in entries}
    retired = sorted(old_ids - new_ids)
    new_hash = _inventory_hash(entries)
    changed = new_hash != previous.get("hash") or bool(retired)
    # Always rewrite: `generated` stamps the last *verification*, not the last
    # change. A write-on-change overlay made every reader treat a healthy,
    # unchanged inventory as stale after ten minutes.
    save_json(LOCAL_INVENTORY_PATH, {
        "schema": 1, "generated": now_iso(), "hash": new_hash,
        "entries": entries, "retired": retired, "verified": True,
    })
    return {"changed": bool(changed), "count": len(entries), "retired": retired}


def local_inventory_overlay():
    data = load_json(LOCAL_INVENTORY_PATH, {})
    entries = data.get("entries")
    return entries if isinstance(entries, list) else []


def prune_inactive_link_models(reg):
    """Hide LM Link device models whose peer is not connected.

    The registry file ships `local:<device>:<model>` entries for linked devices.
    A model on the registry cannot tell whether that device is reachable right
    now, and a disconnected peer answers a bare 400 "invalid model identifier"
    that reads like a broken model. When the link snapshot is known, only
    connected devices survive the read, and their privacy is "cloud": a peer can
    be reached through LM Studio's relay, so it is not LAN.
    """
    active = active_device_ids()
    if active is None:
        return reg          # never elucidated here: keep the historical view
    provider = reg.get("lmstudio-local")
    if not isinstance(provider, dict):
        return reg
    models = provider.get("models")
    if not isinstance(models, list):
        return reg
    kept = []
    for m in models:
        if not isinstance(m, dict):
            kept.append(m)
            continue
        device = _entry_link_device(m)
        if device:
            if device not in active:
                continue    # disconnected peer: it cannot serve this model
            m = dict(m)
            m["privacy"] = "cloud"
        kept.append(m)
    provider["models"] = kept
    return reg


def registry_with_local(reg):
    """Merge synced local/LM Link models into any registry read."""
    overlay = local_inventory_overlay()
    if not overlay:
        return reg
    provider = reg.setdefault("lmstudio-local", {})
    if not isinstance(provider, dict):
        return reg
    models = provider.setdefault("models", [])
    if not isinstance(models, list):
        return reg
    have_ids = {m.get("id") for m in models if isinstance(m, dict)}
    have_api = {m.get("api_model") for m in models
                if isinstance(m, dict) and m.get("api_model")}
    active = active_device_ids()
    # The overlay lists every model this machine or its links can serve, tagged
    # with the device when a link serves it. A registry "local" entry for an
    # api_model that only a device serves is a phantom: attribute it to the
    # device (cloud) while it is connected, and drop it once it is not.
    link_by_api = {}
    for e in overlay:
        api = str((e or {}).get("api_model") or "").strip()
        dev = _entry_link_device(e)
        if api and dev:
            link_by_api[api] = (dev, str((e or {}).get("device") or "").strip())
    if link_by_api:
        kept_local = []
        for row in models:
            if not isinstance(row, dict):
                kept_local.append(row)
                continue
            link = link_by_api.get(str(row.get("api_model") or "").strip())
            if link and not _entry_link_device(row):
                dev, label = link
                if active is not None and dev not in active:
                    continue        # only the link served it, and it is gone
                row = dict(row)
                row["device_id"] = dev
                if label:
                    row["device"] = label
                # It runs on another machine: say so, or every surface reads
                # "lmstudio-local" for a model this Mac does not host.
                row["privacy"] = "cloud"
                row["provider"] = "lmstudio-cloud"
                row["served_by"] = label or dev
            kept_local.append(row)
        models[:] = kept_local
    for entry in overlay:
        if not isinstance(entry, dict):
            continue
        device = _entry_link_device(entry)
        if device:
            # An overlay written while a peer was connected must not keep
            # advertising it after the peer is gone: a disconnected device
            # cannot serve the model, and it is a relay, not LAN.
            if active is not None and device not in active:
                continue
            entry = dict(entry)
            entry["privacy"] = "cloud"
        # Same id, or the same underlying model already in the registry under
        # an older id: never list one model twice.
        if entry.get("id") in have_ids:
            continue
        if entry.get("api_model") and entry["api_model"] in have_api:
            continue
        models.append(entry)
        have_ids.add(entry.get("id"))
        if entry.get("api_model"):
            have_api.add(entry["api_model"])
    return reg


def load_discovery_overlay():
    """Mutable model discoveries refresh/probe own (gemini/cloud/open-net)."""
    d = load_json(DISCOVERY_OVERLAY_PATH,
                  {"version": 1, "updated": None, "providers": {}})
    if not isinstance(d, dict) or not isinstance(d.get("providers"), dict):
        return {"version": 1, "updated": None, "providers": {}}
    return d


def save_discovery_overlay(overlay):
    save_json(DISCOVERY_OVERLAY_PATH, overlay)


_DISCOVERY_POLICY_KEYS = ("tier", "privacy", "family", "speed",
                          "strengths", "capabilities", "capability_class",
                          "context")


def registry_with_discovery(reg):
    """Merge discovered model catalogs into a registry read. The overlay is
    authoritative for which models discovery has seen, but the signed registry
    stays the policy authority: for a model that also exists in the signed
    registry, the signed policy fields (tier/privacy/capabilities/...) win over
    the overlay's, so a newer signed policy is never masked by persistent state."""
    overlay = load_discovery_overlay()
    providers = overlay.get("providers", {})
    for provider in ("gemini", "lmstudio-cloud", "open-net"):
        ov = providers.get(provider)
        if not isinstance(ov, dict):
            continue
        prov = reg.setdefault(provider, {})
        if not isinstance(prov, dict):
            continue
        signed_by_id = {}
        for m in (prov.get("models") or []):
            if isinstance(m, dict):
                signed_by_id[m.get("id") or m.get("name")] = m
        if "models" in ov and isinstance(ov["models"], list):
            merged = []
            for m in ov["models"]:
                if not isinstance(m, dict):
                    merged.append(m)
                    continue
                sm = signed_by_id.get(m.get("id") or m.get("name"))
                if sm:
                    m = dict(m)
                    for k in _DISCOVERY_POLICY_KEYS:
                        if k in sm:
                            m[k] = sm[k]
                elif isinstance(m.get("capabilities"), dict) \
                        and not m.get("capability_sources"):
                    # Overlay claims written before capability provenance are
                    # unverified: the old merger synthesized tools/vision from
                    # absent /models metadata (Groq/HF/NVIDIA) and hardcoded
                    # json:true (and the Gemini default claimed flash-lite had
                    # no tools). An unproven false locked whole providers out,
                    # so treat it as unknown; the next probe or a measured call
                    # records the real value.
                    m = dict(m)
                    caps = dict(m["capabilities"])
                    for cap in ("tools", "json", "vision"):
                        if cap == "json" or caps.get(cap) is False:
                            caps[cap] = None
                    m["capabilities"] = caps
                    m["capability_sources"] = {
                        cap: "unknown" for cap in ("tools", "json", "vision")}
                merged.append(m)
            prov["models"] = merged
        if "retired" in ov:
            prov["retired"] = ov["retired"]
    return reg


# ---------- llama-swap inventory & control ----------
# llama-swap hosts (e.g. JaspurrOS) expose an OpenAI-compatible API and a
# per-model load status via GET /v1/models. The `llamaswap` family appears only
# when a server is configured (config.json `llamaswap.servers`) with a resolvable
# API key, mirroring how the LM Studio local overlay + open-net gating work.

_LLAMASWAP_META = {
    "gemma-4-26b-vision": {"capability_class": "standard", "speed": "medium", "strengths": ["vision", "chat"]},
    "qwen4-35b":   {"capability_class": "strong",   "speed": "medium", "strengths": ["reasoning", "code"]},
    "flint-1.1":   {"capability_class": "standard", "speed": "fast",   "strengths": ["code"]},
    "gemma-4-12b": {"capability_class": "standard", "speed": "medium", "strengths": ["vision", "chat"]},
    "qwen3.5-9b":  {"capability_class": "lite",     "speed": "fast",   "strengths": ["chat", "fast"]},
}
_LLAMASWAP_META_DEFAULT = {"capability_class": "standard", "speed": "medium", "strengths": ["chat", "code"]}


def _llamaswap_config():
    """Merged config.json `llamaswap` block plus top-level `llamaswap_keys`
    (CONFIG_PATH then SKILL_DIR). `llamaswap_keys` is a top-level sibling of
    `llamaswap` in the documented config; this still tolerates the nested form."""
    merged = {}
    keys = {}
    servers = {}
    # SKILL_DIR first, then CONFIG_PATH (the canonical/master home) so the master
    # wins on conflicts. Servers are UNIONed by id, not replaced wholesale: the
    # two files may each declare a different subset of hosts.
    for path in (os.path.join(SKILL_DIR, "config.json"), CONFIG_PATH):
        cfg = load_json(path, {})
        blk = cfg.get("llamaswap") if isinstance(cfg, dict) else None
        if isinstance(blk, dict):
            for k, v in blk.items():
                if k == "servers":
                    continue
                merged[k] = v
            for s in (blk.get("servers") or []):
                if isinstance(s, dict) and s.get("id"):
                    servers[s["id"]] = s
        tk = cfg.get("llamaswap_keys") if isinstance(cfg, dict) else None
        if isinstance(tk, dict):
            keys.update(tk)
    merged["servers"] = list(servers.values())
    if keys:
        merged["llamaswap_keys"] = keys
    return merged


def _llamaswap_servers():
    return _llamaswap_config().get("servers") or []


def _llamaswap_server_by_id(sid):
    return next((s for s in _llamaswap_servers() if s.get("id") == sid), None)


def _llamaswap_key(server):
    """API key: env var named by key_env, else config llamaswap_keys.<id>."""
    env = (server.get("key_env") or "").strip()
    if env:
        val = (os.environ.get(env) or "").strip()
        if val:
            return val
    cfg = _llamaswap_config()
    keys = cfg.get("llamaswap_keys")
    if isinstance(keys, dict):
        val = keys.get(server.get("id"))
        if isinstance(val, str) and val.strip():
            return val.strip()
    return None


def llamaswap_enabled():
    """Family visible only when a configured server has a resolvable key."""
    return any(_llamaswap_key(s) for s in _llamaswap_servers())


def llamaswap_selectable(reg, model):
    sid = (model.get("server") or "").strip()
    server = _llamaswap_server_by_id(sid)
    if not llamaswap_enabled():
        return False
    return bool(server and _llamaswap_key(server))


def _llamaswap_url_candidates(server):
    """[tunnel_base_url, base_url] in preference order, deduped."""
    out = []
    for key in ("tunnel_base_url", "base_url"):
        val = (server.get(key) or "").strip()
        if val:
            val = val.rstrip("/")
            if val not in out:
                out.append(val)
    return out


def _llamaswap_health(url, timeout=1.2):
    try:
        req = urllib.request.Request(url + "/health")
        with _http_open(req, timeout) as resp:
            return 200 <= resp.status < 300
    except urllib.error.HTTPError as e:
        # A keyed server is alive even when it wants a key: 401/403 means
        # reachable, not absent. Treating it as down cost us the fallback.
        return e.code in (401, 403)
    except Exception:  # noqa: BLE001 - offline is the expected miss
        return False


_LLAMASWAP_LAST_GOOD = {}
_LLAMASWAP_LAST_GOOD_TTL = 120.0


def _llamaswap_mark_good(server, base):
    sid = (server or {}).get("id")
    if sid and base:
        _LLAMASWAP_LAST_GOOD[sid] = (base, time.time())


def _llamaswap_ordered_urls(server):
    """Candidates, with the endpoint that last worked promoted for 2 minutes.

    A JIT box that keeps leaving the network answers on the tunnel one minute
    and the LAN address the next; probing every call is wasted latency, so the
    winner of the last call goes first until it ages out or fails."""
    cands = _llamaswap_url_candidates(server)
    sid = (server or {}).get("id")
    hit = _LLAMASWAP_LAST_GOOD.get(sid)
    if hit and time.time() - hit[1] < _LLAMASWAP_LAST_GOOD_TTL:
        base = hit[0]
        if base in cands:
            return [base] + [u for u in cands if u != base]
    return cands


def _llamaswap_pick_url(server, timeout=1.2):
    """Tunnel when configured+reachable, else base_url; last candidate on miss."""
    cands = _llamaswap_url_candidates(server)
    if not cands:
        return None
    for url in cands[:-1]:
        if _llamaswap_health(url, timeout=timeout):
            return url
    return cands[-1]


# Literal loopback / RFC1918 / link-local / IPv6 ULA ranges only. Hostnames are
# NOT resolved: a DNS name could point at a WAN host, and a tunnel or overlay
# (ngrok, Cloudflare, Tailscale 100.64/10, ...) is WAN egress even when the
# peer is yours.
_LAN_NETWORKS = tuple(ipaddress.ip_network(n) for n in (
    "127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
    "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"))
_LAN_NAME_SUFFIXES = (".local", ".lan", ".home.arpa")


def _host_is_lan(host):
    """True only for a loopback/private address or a LAN-only mDNS/RFC8375
    name (`.local`, `.lan`, `.home.arpa`). Everything else is WAN."""
    host = (host or "").strip().lower().strip("[]")
    if not host:
        return False
    if host == "localhost" or host.endswith(_LAN_NAME_SUFFIXES):
        return True
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return False
    if getattr(ip, "ipv4_mapped", None):
        ip = ip.ipv4_mapped
    return any(ip in net for net in _LAN_NETWORKS if net.version == ip.version)


def _llamaswap_server_is_lan(server):
    """True only if EVERY configured URL is loopback/private/LAN-only. A
    public tunnel must not let a server qualify just because its other URL is
    a LAN address, since the tunnel is the one actually used."""
    if not isinstance(server, dict):
        return False
    cands = _llamaswap_url_candidates(server)
    if not cands:
        return False
    return all(_host_is_lan(urllib.parse.urlparse(u).hostname) for u in cands)


def _llamaswap_model_concurrency(server_ids=None):
    """Per-model slot overrides from config `llamaswap.model_concurrency`.

    A llama-swap model started with `--parallel N` can serve N requests at once,
    but the overlay used to hardcode max_concurrency=1, so those slots never got
    used and every job queued behind the first. Keys are the api_model id (or the
    full `llamaswap:<server>:<api>` id); values are clamped to the server."""
    cfg = _llamaswap_config() or {}
    raw = cfg.get("model_concurrency")
    if not isinstance(raw, dict):
        return {}
    out = {}
    for key, value in raw.items():
        name = str(key or "").strip()
        if not name:
            continue
        try:
            n = int(value)
        except (TypeError, ValueError):
            continue
        if n < 1:
            continue
        out[name] = min(n, 16)
    return out


def _llamaswap_allowed_servers(servers=None):
    """Configured llama-swap servers this process may contact or list.

    Sensitive mode never touches a WAN host: any server that is not verifiably
    LAN-only is dropped before a single request is made."""
    rows = list(_llamaswap_servers() if servers is None else servers)
    if sensitive_mode():
        return [s for s in rows if _llamaswap_server_is_lan(s)]
    return rows


def _llamaswap_catalog(url, key, timeout=5):
    """GET /v1/models; returns list of model dicts. Raises on error."""
    req = urllib.request.Request(
        url + "/v1/models", headers={"Authorization": "Bearer " + key})
    with _http_open(req, timeout) as resp:
        data = json.loads(resp.read().decode("utf-8", errors="replace"))
    rows = data.get("data") if isinstance(data, dict) else None
    return [m for m in (rows or []) if isinstance(m, dict) and m.get("id")]


def _llamaswap_status_map(url, key, timeout=5):
    try:
        return {m["id"]: (m.get("status") or {}).get("value")
                for m in _llamaswap_catalog(url, key, timeout)}
    except Exception:  # noqa: BLE001 - live status degrades to unknown
        return {}


def llswap_meta(api_model):
    """Routing metadata for a llama.cpp/llama-swap model. Exact curated keys
    win; otherwise infer from the id/name (llama-server ids are file paths)."""
    low = str(api_model).lower()
    if low in _LLAMASWAP_META:
        return dict(_LLAMASWAP_META[low])
    base = dict(_LLAMASWAP_META_DEFAULT)
    if "coder" in low or "-code" in low or "code-" in low or "starcoder" in low:
        base["strengths"] = ["code", "reasoning", "chat"]
        base["capability_class"] = "strong"
        base["specialty"] = "code"
    # Size tokens with boundaries: `3b` inside `13b` used to make a 13B model
    # lite, and a path segment like `130b-old` matched `30b`.
    sizes = [float(m.group(1)) for m in
             re.finditer(r"(?<![0-9.])([0-9]+(?:\.[0-9]+)?)b(?![0-9a-z])", low)]
    largest = max(sizes) if sizes else None
    if largest is not None and largest >= 30:
        base["capability_class"] = "strong"
    elif largest is not None and largest <= 4 \
            and base["capability_class"] != "strong":
        base["capability_class"] = "lite"
    if "vl" in low or "vision" in low or "llava" in low:
        base["strengths"] = list(dict.fromkeys(base["strengths"] + ["vision"]))
    return base


def llamaswap_inventory_entries(servers=None):
    """Registry-shaped overlay entries from allowed servers. Never raises."""
    return _llamaswap_inventory_scan(servers)[0]


def _llamaswap_inventory_scan(servers=None):
    """(entries, failed_server_ids).

    A server that cannot be catalogued contributes no entries and is reported in
    `failed`, so the caller can retain its last known entries instead of
    publishing an overlay that looks like the server was deleted."""
    entries = []
    failed = set()
    for server in _llamaswap_allowed_servers(servers):
        sid = (server.get("id") or "").strip()
        key = _llamaswap_key(server)
        if not sid:
            continue
        if not key:
            failed.add(sid)
            continue
        url = _llamaswap_pick_url(server)
        if not url:
            failed.add(sid)
            continue
        try:
            catalog = _llamaswap_catalog(url, key)
        except Exception:  # noqa: BLE001 - an unreachable server contributes nothing
            failed.add(sid)
            continue
        for m in catalog:
            api = m.get("id")
            meta = llswap_meta(api)
            caps = m.get("capabilities") or {}
            arch = m.get("architecture") if isinstance(m.get("architecture"), dict) else {}
            modalities = "".join(arch.get("input_modalities")
                                  or m.get("input_modalities") or [])
            overrides = _llamaswap_model_concurrency()
            slots = overrides.get(api) or overrides.get("llamaswap:%s:%s" % (sid, api)) or 1
            entries.append({
                "id": "llamaswap:%s:%s" % (sid, api),
                "name": "llamaswap:%s:%s" % (sid, api),
                "server": sid,
                "api_model": api,
                "family": "llamaswap",
                "tier": "free",
                "privacy": "remote",
                "max_concurrency": max(1, int(slots)),
                "context": (int(m.get("context_length")
                                    or (m.get("meta") or {}).get("n_ctx") or 0) or None),
                "capability_class": meta["capability_class"],
                "speed": meta["speed"],
                "strengths": meta["strengths"],
                "specialty": meta.get("specialty"),
                "capabilities": {
                    "text": True,
                    # llama-swap frequently reports a null architecture and no
                    # input modalities even for genuine VLMs, so `image in
                    # modalities` alone wrongly gates real vision models out of
                    # vision tasks.  Fall back to the curated name-strength
                    # inference (a "vision" strength) when modality metadata is
                    # absent.
                    "vision": bool("image" in modalities)
                              or "vision" in meta["strengths"],
                    # Missing capability metadata is unknown (None), not False:
                    # an omitted field is not evidence the server rejects tools
                    # or JSON mode. Only an explicit bool rejects a need.
                    "tools": _open_net_flag(
                        caps, ("function_calling", "tools", "tool_calling")),
                    "json": _open_net_flag(
                        caps, ("structured_outputs", "structured_output",
                               "response_format", "json_mode")),
                    "stream": True,
                },
                "capability_sources": {
                    "vision": ("provider_metadata" if "image" in modalities
                               else "inferred" if "vision" in meta["strengths"]
                               else "unknown"),
                    "tools": ("provider_metadata"
                              if _open_net_flag(
                                  caps, ("function_calling", "tools",
                                         "tool_calling")) is not None
                              else "unknown"),
                    "json": ("provider_metadata"
                             if _open_net_flag(
                                 caps, ("structured_outputs",
                                        "structured_output",
                                        "response_format", "json_mode"))
                             is not None else "unknown"),
                },
            })
    return sorted(entries, key=lambda e: e["id"]), failed


def llamaswap_inventory_overlay():
    data = load_json(LLAMASWAP_INVENTORY_PATH, {})
    entries = data.get("entries")
    return entries if isinstance(entries, list) else []


def _llamaswap_config_readable():
    """True only when config.json parses. A truncated or half-written config must
    never be mistaken for "the user removed the servers"."""
    try:
        with open(CONFIG_PATH, encoding="utf-8") as fh:
            json.load(fh)
        return True
    except (OSError, ValueError):
        return False


def llamaswap_inventory_stale():
    """Server ids whose last catalogue fetch failed and whose entries are cached."""
    data = load_json(LLAMASWAP_INVENTORY_PATH, {})
    stale = data.get("stale_servers")
    return sorted(stale) if isinstance(stale, list) else []


def sync_llamaswap_inventory(force=False):
    """Refresh the llamaswap overlay from configured servers. Never raises.

    A server that cannot be catalogued keeps its last known entries. Replacing
    the overlay with whatever answered in the last few seconds used to empty it
    on a single blip: every LAN model vanished, `dispatch` saw no candidates and
    queued jobs died with unknown_model while the servers were healthy."""
    now = time.time()
    # Sensitive mode always re-filters: a cached overlay may still hold entries
    # from servers that are not LAN-only.
    if not force and not sensitive_mode() and _LLAMASWAP_SYNC_AT["at"] \
            and now - _LLAMASWAP_SYNC_AT["at"] < 30:
        return {"changed": False, "skipped": True, "count": 0, "stale": llamaswap_inventory_stale()}
    if not _llamaswap_servers():
        # Dropping the cache is destructive, so it only happens on an explicit
        # forced sync of a config that actually parses and genuinely lists no
        # servers. An unreadable config (the app rewrites it, a partial write, a
        # crash) keeps the overlay instead of erasing every LAN model.
        before = llamaswap_inventory_overlay()
        if force and before and _llamaswap_config_readable():
            save_json(LLAMASWAP_INVENTORY_PATH,
                      {"version": 1, "updated": now_iso(), "entries": []})
            return {"changed": True, "count": 0, "stale": []}
        return {"changed": False, "count": len(before), "stale": llamaswap_inventory_stale()}
    if not llamaswap_enabled():
        return {"changed": False, "count": 0, "stale": llamaswap_inventory_stale()}
    # Catalogue outside the lock: the scan is HTTP against each server (up to a
    # 5 s timeout each), and holding the lock across it made every other thread
    # that wanted the overlay wait on the network.
    entries, failed = _llamaswap_inventory_scan()
    with _LLAMASWAP_SYNC_LOCK:
        try:
            before = llamaswap_inventory_overlay()
            if failed and before:
                # Keep last known entries for servers we could not reach, and
                # prefer fresh entries for servers that did answer.
                fresh_ids = {e.get("id") for e in entries}
                carried = [e for e in before
                           if e.get("server") in failed and e.get("id") not in fresh_ids]
                if carried:
                    entries = sorted(entries + carried, key=lambda e: e["id"])
                if not entries:
                    entries = before
            stale = sorted(failed)
            payload = {"version": 1, "updated": now_iso(), "entries": entries}
            if stale:
                payload["stale_servers"] = stale
            changed = (json.dumps(entries, sort_keys=True)
                       != json.dumps(before, sort_keys=True)
                       or stale != llamaswap_inventory_stale())
            if changed or force:
                save_json(LLAMASWAP_INVENTORY_PATH, payload)
            return {"changed": bool(changed), "count": len(entries), "stale": stale}
        except Exception:  # noqa: BLE001 - sync must never block routing
            return {"changed": False, "count": 0, "stale": llamaswap_inventory_stale()}


def registry_with_llamaswap(reg):
    """Merge the llamaswap overlay into any registry read (family stays hidden
    when nothing is configured / no key)."""
    overlay = llamaswap_inventory_overlay()
    if not overlay:
        return reg
    provider = reg.setdefault("llamaswap", {})
    if not isinstance(provider, dict):
        return reg
    models = provider.setdefault("models", [])
    if not isinstance(models, list):
        return reg
    have_ids = {m.get("id") for m in models if isinstance(m, dict)}
    have_skeys = {(m.get("server"), m.get("api_model")) for m in models
                  if isinstance(m, dict) and m.get("api_model")}
    for entry in overlay:
        if not isinstance(entry, dict):
            continue
        if not llamaswap_selectable(reg, entry):
            continue
        skeys = (entry.get("server"), entry.get("api_model"))
        if entry.get("id") in have_ids:
            continue
        if entry.get("api_model") and skeys in have_skeys:
            continue  # same model on the same server under an older id
        models.append(entry)
        have_ids.add(entry.get("id"))
        if entry.get("api_model"):
            have_skeys.add(skeys)
    return reg


def llamaswap_server_reachable(sid, timeout=1.2):
    server = _llamaswap_server_by_id(sid)
    if not server:
        return False
    url = _llamaswap_pick_url(server, timeout)
    return bool(url and _llamaswap_health(url, timeout))


def llamaswap_auto():
    return bool(_llamaswap_config().get("auto_swap"))


def llamaswap_prewarm(server, api_model, key=None, url=None, timeout=30):
    """Force a load by posting a minimal completion, then read live status."""
    key = key or _llamaswap_key(server)
    url = url or _llamaswap_pick_url(server)
    body = json.dumps({"model": api_model,
                       "messages": [{"role": "user", "content": "ping"}],
                       "max_tokens": 1, "stream": False}).encode("utf-8")
    req = urllib.request.Request(
        url + "/v1/chat/completions", data=body,
        headers={"Content-Type": "application/json",
                 "Authorization": "Bearer " + key})
    with _http_open(req, timeout) as resp:
        json.loads(resp.read().decode("utf-8", errors="replace"))
    return (_llamaswap_status_map(url, key).get(api_model) or "loaded")


def llamaswap_load_model(selector, server_id=None):
    """Resolve selector to (server, api_model, live_status). Raises via fail()."""
    sid, api = server_id, None
    if selector.startswith("llamaswap:"):
        parts = selector.split(":")
        sid = parts[1] if len(parts) >= 3 else sid
        api = ":".join(parts[2:]) if len(parts) >= 3 else None
        if not api:
            fail(EXIT_POLICY, "bad_model", "malformed llamaswap model id: %s" % selector)
    api = api or selector
    allowed = _llamaswap_allowed_servers()
    if sensitive_mode():
        # Fail closed before any request: sensitive mode only reaches servers
        # whose every configured URL is LAN-only.
        if sid:
            target = _llamaswap_server_by_id(sid)
            if not target or not _llamaswap_server_is_lan(target):
                fail(EXIT_POLICY, "privacy_domain",
                     "sensitive mode is on; llama-swap server '%s' is not "
                     "LAN-only (WAN blocked)" % sid)
        elif not allowed:
            fail(EXIT_POLICY, "privacy_domain",
                 "sensitive mode is on; no LAN-only llama-swap server is "
                 "configured (WAN blocked)")
    if not sid:
        hosts = _llamaswap_servers_hosting(api, allowed)
        if len(hosts) == 1:
            sid = hosts[0]
        elif len(hosts) > 1:
            fail(EXIT_POLICY, "ambiguous",
                 "model '%s' is hosted on multiple llama-swap servers (%s); "
                 "pass --server" % (selector, ", ".join(sorted(hosts))))
        else:
            fail(EXIT_POLICY, "unknown_model",
                 "model '%s' is not hosted by any configured llama-swap server"
                 % selector)
    server = _llamaswap_server_by_id(sid)
    if not server:
        fail(EXIT_POLICY, "unknown_server",
             "no llama-swap server '%s' configured" % sid)
    key = _llamaswap_key(server)
    if not key:
        fail(EXIT_POLICY, "api_key", "no key for llama-swap server '%s'" % sid)
    url = _llamaswap_pick_url(server)
    if not url or not _llamaswap_health(url):
        fail(EXIT_FAIL, "unreachable",
             "llama-swap server '%s' is not reachable" % sid)
    status = llamaswap_prewarm(server, api, key=key, url=url)
    return sid, api, status


def cmd_llamaswap_status(args):
    servers = _llamaswap_allowed_servers()
    if getattr(args, "server", None):
        servers = [s for s in servers if s.get("id") == args.server]
    rows = []
    for server in servers:
        key = _llamaswap_key(server)
        sid = server.get("id")
        if not key:
            continue
        url = _llamaswap_pick_url(server)
        if not url:
            continue
        status = _llamaswap_status_map(url, key)
        try:
            catalog = _llamaswap_catalog(url, key)
        except Exception:  # noqa: BLE001 - degraded to empty
            catalog = []
        for m in catalog:
            api = m.get("id")
            rows.append({"id": "llamaswap:%s:%s" % (sid, api),
                         "server": sid, "api_model": api,
                         "context": int(m.get("context_length") or 0) or None,
                         "status": status.get(api, "unknown")})
    if getattr(args, "json", False):
        print(json.dumps(rows, indent=2))
        return 0
    for r in rows:
        print("%s | status=%s | ctx=%s" % (r["id"], r["status"], r.get("context")))
    if not rows:
        print("no llama-swap models configured/running")
    return 0


def cmd_llamaswap_load(args):
    try:
        sid, api, status = llamaswap_load_model(args.model,
                                                getattr(args, "server", None))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", errors="replace")[:400]
        if e.code in (401, 403):
            fail(EXIT_POLICY, "auth",
                 "llama-swap auth failed (HTTP %d): %s" % (e.code, detail))
        if e.code == 404:
            fail(EXIT_POLICY, "unknown_model",
                 "llama-swap model '%s' rejected (HTTP 404): %s"
                 % (args.model, detail))
        fail(EXIT_FAIL, "http_%d" % e.code, detail)
    except urllib.error.URLError as e:
        fail(EXIT_FAIL, "unreachable", "llama-swap unreachable: %s" % e)
    print(json.dumps({"server": sid, "api_model": api, "status": status}))
    return 0


def _llamaswap_servers_hosting(api, servers):
    """Configured servers whose live catalog actually hosts `api`."""
    hosts = []
    for server in servers:
        sid = (server.get("id") or "").strip()
        key = _llamaswap_key(server)
        if not sid or not key:
            continue
        url = _llamaswap_pick_url(server)
        if not url:
            continue
        if api in _llamaswap_status_map(url, key):
            hosts.append(sid)
    return hosts


def cmd_llamaswap_sync(args):
    result = sync_llamaswap_inventory(force=getattr(args, "force", False))
    if getattr(args, "json", False):
        print(json.dumps(result, indent=2))
    else:
        print("llamaswap: %d models synced%s%s"
              % (result.get("count", 0),
                 " (unchanged)" if not result.get("changed") else "",
                 (" (stale: %s)" % ", ".join(result["stale"]))
                 if result.get("stale") else ""))
    return 0


def cmd_llamaswap_list(args):
    sync_llamaswap_inventory()
    reg = load_registry_strict()
    allowed_ids = {s.get("id") for s in _llamaswap_allowed_servers()}
    rows = []
    for m in (reg.get("llamaswap") or {}).get("models", []):
        if not llamaswap_selectable(reg, m):
            continue
        if m.get("server") not in allowed_ids:
            continue
        rows.append({"id": m.get("id"), "api_model": m.get("api_model"),
                     "server": m.get("server"), "context": m.get("context"),
                     "capability_class": m.get("capability_class")})
    if getattr(args, "json", False):
        print(json.dumps(rows, indent=2))
        return 0
    for r in rows:
        print("%s | %s | ctx=%s" % (r["id"], r["capability_class"], r.get("context")))
    if not rows:
        print("no llama-swap models configured")
    return 0


def _keychain_api_key():
    """Read the Gemini key from the login Keychain (written by the app).
    Falls back to the pre-rename service name so upgrades keep working."""
    for service in ("CowcatAIGeminiKey", "BionicMetalGeminiKey"):
        try:
            proc = subprocess.run(
                ["/usr/bin/security", "find-generic-password", "-s", service, "-w"],
                capture_output=True, text=True, timeout=5)
            if proc.returncode == 0:
                val = (proc.stdout or "").strip()
                if val:
                    return val
        except Exception:  # noqa: BLE001 - keychain absent is normal on CI
            pass
    return None


def load_api_key():
    key = (os.environ.get("GEMINI_API_KEY") or "").strip()
    if key:
        return key
    # Keychain lookups shell out to `security`, which triggers a GUI prompt on
    # macOS every time the item's ACL does not match the caller. The app already
    # passes the key through GEMINI_API_KEY, so this fallback stays off unless
    # explicitly enabled for CLI use.
    if os.environ.get("MODEL_ROUTER_KEYCHAIN") == "1":
        key = _keychain_api_key()
        if key:
            return key
    for path in (CONFIG_PATH,
                 os.path.join(SKILL_DIR, "config.json"),
                 os.path.join(LEGACY_HOME, "config.json")):
        cfg = load_json(path, {})
        found = (cfg.get("api_key") or "").strip()
        if found:
            return found
    return None


def pacific_today():
    return datetime.now(PACIFIC).date().isoformat()


def now_iso():
    return datetime.now(PACIFIC).isoformat()


def workspace_label():
    return (os.environ.get("MODEL_ROUTER_WORKSPACE") or "").strip() \
        or os.path.basename(os.getcwd()) or "unknown-ws"


@contextmanager
def state_lock():
    """Serialize state mutations across workspaces/sessions (advisory flock)."""
    os.makedirs(STATE_DIR, exist_ok=True)
    fd = os.open(LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o644)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)


# ---------- quota / cost ----------

def model_tail(model_name):
    """Trailing identity of a model id: `local:dev:owner/name` -> `name`.

    Two ids that differ only by device/provider prefix can still be the same
    weights on disk; identity checks (autoreview self-judging) compare this.
    """
    ident = canonical_model(model_name)
    return ident.rsplit(":", 1)[-1].rsplit("/", 1)[-1].strip().lower()


def canonical_model(model_name):
    return (model_name or "").replace("models/", "").strip()


def family_of(model_name):
    n = (model_name or "").lower().replace("models/", "")
    if "gemma" in n:
        return "gemma4-api"
    if not n.startswith("gemini"):
        return "gemini-other"
    if "flash-lite" in n:
        return "gemini-flash-lite"
    if "-pro" in n or "pro-" in n or n.endswith("pro"):
        return "gemini-pro"
    if "flash" in n:
        return "gemini-flash"
    return "gemini-other"


def effective_limits(reg, fam):
    """One quota view for call/dispatch/list/status: billing-aware, rpd semantics kept."""
    lim = dict((reg.get("quota_limits") or {}).get(fam) or {"rpm": 5, "rpd": 20})
    if reg.get("billing_active"):
        if lim.get("paid_rpm") is not None:
            lim["rpm"] = lim["paid_rpm"]
        if lim.get("paid_rpd") is not None:
            lim["rpd"] = lim["paid_rpd"]
    return lim


def price_for(reg, ident, family):
    pricing = reg.get("pricing", {})
    bare = ident.replace("models/", "")
    for entry in pricing.get("models", []):
        if entry.get("name") == bare:
            return entry
    return (pricing.get("families") or {}).get(family)


def compute_cost(reg, provider, ident, family, in_tok, out_tok):
    """Return (actual_or_None, notional_or_None). None = pricing unknown."""
    if provider in ("lmstudio-local", "llamaswap"):
        return 0.0, 0.0
    if provider == "copilot":
        # Included in the GitHub plan: no per-token bill or notional cost.
        # Keep this explicit so a custom registry without copilot pricing
        # still books usage as $0 rather than "unpriced".
        return 0.0, 0.0
    entry = price_for(reg, ident, family)
    if not entry:
        return None, None
    ri, ro = entry.get("in_per_mtok"), entry.get("out_per_mtok")
    if ri is None or ro is None:
        return None, None
    notional = (in_tok * float(ri) + out_tok * float(ro)) / 1e6
    billed = bool(reg.get("billing_active")) or provider == "lmstudio-cloud"
    actual = notional if billed else 0.0
    return round(actual, 6), round(notional, 6)


def load_state():
    state = load_json(STATE_PATH, {"version": 1, "days": {}})
    if not isinstance(state, dict) or not isinstance(state.get("days"), dict):
        state = {"version": 1, "days": {}}
    # No pruning here: the monthly spend cap and `cost --days N` read this
    # map, and dropping days on read silently turned a calendar-month cap into
    # a rolling week. Retention belongs to an explicit compaction, not to every
    # ledger read.
    state.setdefault("days", {})
    return state


def day_family(state, day, family):
    return state.setdefault("days", {}) \
        .setdefault(day, {"families": {}, "decisions": []}) \
        ["families"].setdefault(family, {"requests": 0, "input_tokens": 0,
                                         "output_tokens": 0, "call_times": [],
                                         "token_times": []})


def today_family(state, family):
    return day_family(state, pacific_today(), family)


def prune_call_times(fe, max_entries=400):
    fam_now = datetime.now(PACIFIC)

    def _recent(items, key):
        out = []
        for item in items or []:
            try:
                stamp = item[key] if key else item
                if fam_now - datetime.fromisoformat(stamp) < timedelta(minutes=5):
                    out.append(item)
            except (TypeError, ValueError, KeyError):
                continue
        return out[-max_entries:]

    fe["call_times"] = _recent(fe.get("call_times", []), None)
    fe["token_times"] = _recent(fe.get("token_times", []), "ts")
    for bucket in (fe.get("by_class") or {}).values():
        if not isinstance(bucket, dict):
            continue
        if bucket.get("call_times"):
            bucket["call_times"] = _recent(bucket["call_times"], None)
        if bucket.get("token_times"):
            bucket["token_times"] = _recent(bucket["token_times"], "ts")


def _quota_reset_text():
    """Short human reset stamp: daily quotas reset at Pacific midnight."""
    now = datetime.now(PACIFIC)
    reset = (now + timedelta(days=1)).replace(hour=0, minute=0, second=0,
                                              microsecond=0)
    hour = reset.hour % 12 or 12
    ampm = "AM" if reset.hour < 12 else "PM"
    return "%s %d, %d:%02d %s PT" % (reset.strftime("%b"), reset.day,
                                      hour, reset.minute, ampm)


def check_quota(state, family, limits, day=None, input_tokens=0,
                klass=None):
    """Check RPD hard stop, RPM window, daily input-token and TPM budgets.

    Caller must hold state_lock. Returns (ok, reason, retry_after_s).
    Never sleeps. Reasons are kept short for the UI status strip; the exact
    numbers live in the usage ledger. `klass` selects the per-class daily
    token cap switch; when that class's cap is off, `tpd_input` is not
    enforced (request and per-minute limits stay in force)."""
    fe = day_family(state, day or pacific_today(), family)
    rpd = limits.get("rpd")
    if rpd is not None:
        if rpd == 0:
            return False, ("%s has 0 requests/day on this tier" % family), 0
        if fe["requests"] >= rpd:
            return False, ("Requests exhausted until %s" % _quota_reset_text()), 0
    rpm = limits.get("rpm")
    if rpm:
        now = datetime.now(PACIFIC)
        recent = [t for t in fe["call_times"]
                  if now - datetime.fromisoformat(t) < timedelta(minutes=1)]
        if len(recent) >= rpm:
            oldest = datetime.fromisoformat(min(recent))
            return False, "Rate limit hit; retry shortly", \
                max(1.0, 60.0 - (now - oldest).total_seconds() + 1.0)
    tpd = limits.get("tpd_input")
    if tpd:
        bounds = bounds_config()
        if daily_token_cap_enabled(bounds, family, klass):
            used_day = _capped_family_input_tokens(fe, bounds, family)
            if used_day + max(0, int(input_tokens)) > tpd:
                return False, ("Tokens exhausted until %s" % _quota_reset_text()), 0
    tpm = limits.get("tpm_input")
    if tpm:
        now = datetime.now(PACIFIC)
        recent_tok = [e for e in fe.get("token_times", [])
                      if now - datetime.fromisoformat(e["ts"]) < timedelta(minutes=1)]
        used = sum(int(e.get("n", 0)) for e in recent_tok)
        if used + max(0, int(input_tokens)) > tpm:
            if max(0, int(input_tokens)) > tpm:
                # One request alone exceeds the per-minute budget: waiting out
                # the window can never admit it, so do not sleep on --wait.
                return False, ("Token rate limit hit: this request needs ~%d "
                               "input tokens, more than the %d/min budget"
                               % (max(0, int(input_tokens)), tpm)), 0
            oldest = min(datetime.fromisoformat(e["ts"]) for e in recent_tok) \
                if recent_tok else now
            return False, "Token rate limit hit; retry shortly", \
                max(1.0, 60.0 - (now - oldest).total_seconds() + 1.0)
    return True, "", 0


def apply_usage(fe, in_tokens=0, out_tokens=0, duration_s=None,
                cost_actual=None, cost_notional=None, ws=None, ws_requests=1,
                klass=None):
    """Accumulate usage into a family entry; never touches requests/call_times.

    `klass` (ModelTaxonomy: one class per provider) keeps the local tier
    separable inside a shared family bucket: LAN models also live in
    `lmstudio-local`, and local must never be pooled with them."""
    fe["input_tokens"] += in_tokens
    fe["output_tokens"] += out_tokens
    if klass:
        bc = fe.setdefault("by_class", {}).setdefault(
            klass, {"requests": 0, "in": 0, "out": 0, "cost_usd": 0.0})
        bc["requests"] += ws_requests
        bc["in"] += in_tokens
        bc["out"] += out_tokens
        if cost_actual:
            bc["cost_usd"] = round(bc.get("cost_usd", 0.0) + float(cost_actual), 6)
    if ws:
        w = fe.setdefault("by_ws", {}).setdefault(
            ws, {"requests": 0, "in": 0, "out": 0})
        w["requests"] += ws_requests
        w["in"] += in_tokens
        w["out"] += out_tokens
    if cost_actual is None:
        fe["unpriced"] = fe.get("unpriced", 0) + 1
    else:
        fe["cost_usd"] = round(fe.get("cost_usd", 0.0) + cost_actual, 6)
        fe["notional_usd"] = round(fe.get("notional_usd", 0.0) + (cost_notional or 0.0), 6)
    if duration_s is not None and duration_s > 0:
        lat = fe.setdefault("lat", {"n": 0, "sum": 0.0, "min": None, "max": None})
        lat["n"] += 1
        lat["sum"] += duration_s
        lat["min"] = duration_s if lat["min"] is None else min(lat["min"], duration_s)
        lat["max"] = duration_s if lat["max"] is None else max(lat["max"], duration_s)


def record_call(state, family, in_tokens=0, out_tokens=0, duration_s=None,
                cost_actual=None, cost_notional=None, ws=None, requests=1,
                klass=None):
    """One-shot record of completed call(s); all dimensions stay consistent."""
    fe = today_family(state, family)
    n = max(1, int(requests))
    fe["requests"] += n
    apply_usage(fe, in_tokens, out_tokens, duration_s, cost_actual,
                cost_notional, ws, ws_requests=n, klass=klass)
    ts = now_iso()
    fe["call_times"].extend([ts] * n)
    if in_tokens:
        fe.setdefault("token_times", []).append({"ts": ts, "n": int(in_tokens)})
    if klass:
        # Per-class timestamps let a mixed family (on-device local + LM Link
        # peers share `lmstudio-local`) keep its rolling windows apart.
        cb = fe.setdefault("by_class", {}).setdefault(
            klass, {"requests": 0, "in": 0, "out": 0, "cost_usd": 0.0})
        cb.setdefault("call_times", []).extend([ts] * n)
        if in_tokens:
            cb.setdefault("token_times", []).append(
                {"ts": ts, "n": int(in_tokens)})
    prune_call_times(fe)


def record_cache_hit(fam, ws):
    with state_lock():
        st = load_state()
        fe = today_family(st, fam)
        fe["cache_hits"] = fe.get("cache_hits", 0) + 1
        if ws:
            w = fe.setdefault("by_ws", {}).setdefault(ws, {"requests": 0, "in": 0, "out": 0})
            w["cache_hits"] = w.get("cache_hits", 0) + 1
        save_json(STATE_PATH, st)


# ---------- reservations (durable quota journal) ----------

def load_reservations():
    r = load_json(RES_PATH, {"version": 1, "next": 1, "items": {}})
    if not isinstance(r, dict) or not isinstance(r.get("items"), dict):
        r = {"version": 1, "next": 1, "items": {}}
    return r


def save_reservations(r):
    save_json(RES_PATH, r)


def reconcile_stale_reservations(rf, now=None):
    """Pending reservations older than RES_STALE_SECONDS are marked unknown."""
    now = now or datetime.now(PACIFIC)
    changed = 0
    for item in rf.get("items", {}).values():
        if item.get("status") != "pending":
            continue
        try:
            started = datetime.fromisoformat(item.get("started", ""))
        except (TypeError, ValueError):
            started = now
        if (now - started).total_seconds() > RES_STALE_SECONDS:
            item["status"] = "unknown"
            item["note"] = "stale pending reconciled (delivery unverifiable)"
            item["finished"] = item.get("finished") or now.isoformat()
            changed += 1
    return changed


def settle_failed(rid, note=""):
    """Definite rejection (HTTP 4xx/daily 429 or provably pre-delivery): reclaim slot."""
    with state_lock():
        st = load_state()
        rf = load_reservations()
        item = rf["items"].get(rid)
        if not item or item.get("status") != "pending":
            return  # a reservation settles once; late repeats are no-ops
        fe = day_family(st, item["day"], item["family"])
        fe["requests"] = max(0, fe["requests"] - 1)
        try:
            fe.get("call_times", []).remove(item["started"])
        except ValueError:
            pass
        token_ts = item.get("token_ts", item.get("started"))
        fe["token_times"] = [e for e in fe.get("token_times", [])
                             if e.get("ts") != token_ts]
        w = (fe.get("by_ws") or {}).get(item.get("ws"))
        if w:
            w["requests"] = max(0, w.get("requests", 0) - 1)
        item["status"] = "failed"
        item["note"] = note[:200]
        item["finished"] = now_iso()
        if item.get("model"):
            _circuit_record_locked(item["model"], False)
        save_json(STATE_PATH, st)
        save_reservations(rf)


def settle_unknown(rid, note=""):
    """Ambiguous outcome (timeout/malformed/interrupt): keep slot counted."""
    with state_lock():
        rf = load_reservations()
        item = rf["items"].get(rid)
        if not item or item.get("status") != "pending":
            return  # already settled: keep the first outcome
        item["status"] = "unknown"
        item["note"] = note[:200]
        item["finished"] = now_iso()
        save_reservations(rf)


def settle_success(rid, in_tok, out_tok, cost_actual, cost_notional,
                   duration_s, model_version, actual_family=None, actual_model=None):
    with state_lock():
        st = load_state()
        rf = load_reservations()
        item = rf["items"].get(rid)
        if not item or item.get("status") != "pending":
            return  # a late success after reconcile must not double-count
        day = item.get("day", pacific_today())
        requested_fam = item.get("family", "gemini-other")
        fam = actual_family or requested_fam
        ws = item.get("ws")
        if fam != requested_fam:
            # The provider served an alias in a different quota family. Move the
            # admission slot atomically so the ledger reflects the real family.
            req_fe = day_family(st, day, requested_fam)
            req_fe["requests"] = max(0, req_fe["requests"] - 1)
            req_fe["call_times"] = [t for t in req_fe.get("call_times", [])
                                    if t != item.get("started")]
            token_ts = item.get("token_ts", item.get("started"))
            req_fe["token_times"] = [e for e in req_fe.get("token_times", [])
                                     if e.get("ts") != token_ts]
            actual_fe = day_family(st, day, fam)
            actual_fe["requests"] += 1
            actual_fe.setdefault("call_times", []).append(item.get("started") or now_iso())
            if token_ts:
                actual_fe.setdefault("token_times", []).append(
                    {"ts": token_ts, "n": int(item.get("estimated_input_tokens", 0))})
            item["reconciled_from"] = requested_fam
            item["family"] = fam
        fe = day_family(st, day, fam)  # pinned to reservation day (midnight-safe)
        # Replace the admission-time input estimate with the provider's actual
        # prompt tokens: the rolling TPM window must count what was really sent,
        # not the guess made before the request body existed.
        token_ts = item.get("token_ts", item.get("started"))
        for entry in fe.get("token_times", []):
            if entry.get("ts") == token_ts:
                entry["n"] = int(in_tok)
        apply_usage(fe, in_tok, out_tok, duration_s, cost_actual, cost_notional, ws=ws)
        item.update(status="succeeded", tokens_in=in_tok, tokens_out=out_tok,
                    cost_actual=cost_actual, cost_notional=cost_notional,
                    duration_s=duration_s, model_version=model_version,
                    actual_model=actual_model or model_version,
                    finished=now_iso())
        if item.get("model"):
            _circuit_record_locked(item["model"], True)
        save_json(STATE_PATH, st)
        save_reservations(rf)


# ---------- activity / tasks ----------

def load_runtime():
    return load_json(RUNTIME_PATH, {"version": 1, "blacklist": [], "running": []})


def save_runtime(rt):
    save_json(RUNTIME_PATH, rt)


def blacklist_models(rt=None):
    """Canonical ids on the dispatcher blacklist (manual-use only)."""
    rt = rt if isinstance(rt, dict) else load_runtime()
    return {canonical_model(b.get("model") or "")
            for b in (rt.get("blacklist") or [])
            if isinstance(b, dict) and b.get("model")}


def blacklist_refusal(selector, rt=None):
    """Refusal text when `selector` must not receive delegated work.

    The blacklist is a routing gate, not a UI hide: the user may still pick a
    blacklisted model manually in chat (direct `call`/`openai-call`). It only
    stops the dispatcher from routing delegated or automatic work (dispatch,
    interact, queue jobs, retries, autoswitch, auto-review) to it."""
    key = canonical_model(selector or "")
    if key and key in blacklist_models(rt):
        return ("%s is on the dispatcher blacklist (manual user selection only); "
                "the dispatcher never routes delegated or automatic work to it — "
                "leave the model unset and let the dispatcher choose another"
                % selector)
    return None


def add_activity(ws, event, task="", model="", note="", tid=""):
    feed = load_json(ACTIVITY_PATH, [])
    feed.append({"ts": now_iso(), "ws": ws, "event": event, "task": task[:200],
                 "model": model, "note": note[:200], "id": tid})
    save_json(ACTIVITY_PATH, feed[-300:])


def task_fingerprint(text):
    norm = " ".join((text or "").lower().split())
    return hashlib.sha256(norm.encode("utf-8")).hexdigest()[:16]


def load_tasks():
    store = load_json(TASKS_PATH, None)
    if store is None or not isinstance(store, dict) or not isinstance(store.get("tasks"), dict):
        store = {"version": 1, "tasks": {}}
        # one-time migration: reconstruct open tasks from legacy activity feed
        open_map = {}
        for e in load_json(ACTIVITY_PATH, []):
            key = (e.get("ws"), e.get("task", ""))
            if e.get("event") == "start":
                open_map[key] = e
            elif e.get("event") in ("finish", "fail"):
                open_map.pop(key, None)
        for i, e in enumerate(open_map.values()):
            tid = "legacy%02d%s" % (i, secrets.token_hex(2))
            store["tasks"][tid] = {
                "id": tid, "ws": e.get("ws", "?"), "task": e.get("task", "")[:200],
                "model": e.get("model", ""), "note": "", "status": "open",
                "started": e.get("ts", now_iso()), "finished": None,
                "heartbeat": e.get("ts"), "lease_expires": None,
                "fingerprint": task_fingerprint(e.get("task", ""))}
    # harden records in memory
    for tid, t in list(store["tasks"].items()):
        if not isinstance(t, dict):
            del store["tasks"][tid]
            continue
        st = t.get("started")
        try:
            dt = datetime.fromisoformat(st)
            if dt.tzinfo is None:
                t["started"] = dt.replace(tzinfo=PACIFIC).isoformat()
        except (TypeError, ValueError):
            t["started"] = now_iso()
        t.setdefault("fingerprint", task_fingerprint(t.get("task", "")))
        t.setdefault("status", "open")
    return store


def save_tasks(store):
    save_json(TASKS_PATH, store)


def open_tasks(store=None):
    """Open, non-expired tasks. Lease expiry hides abandoned tasks (TTL 24h fallback)."""
    store = store or load_tasks()
    now = datetime.now(PACIFIC)
    out = []
    for t in store.get("tasks", {}).values():
        if t.get("status") != "open":
            continue
        lease = t.get("lease_expires")
        if lease:
            try:
                if datetime.fromisoformat(lease) < now:
                    continue
            except (TypeError, ValueError):
                pass
        else:
            try:
                if now - datetime.fromisoformat(t.get("started", "")) > timedelta(hours=24):
                    continue
            except (TypeError, ValueError):
                pass
        out.append(t)
    out.sort(key=lambda t: t.get("started", ""))
    return out


# ---------- policy gate ----------

def paid_enabled():
    """Machine-local paid-model toggle, shared by every cowcat.ai instance
    on this Mac (all read the same dispatcher config.json). Default: off."""
    cfg = load_json(CONFIG_PATH, {})
    return bool(cfg.get("paid_enabled", False))


def set_paid_enabled(value):
    with state_lock():
        cfg = load_json(CONFIG_PATH, {})
        cfg["paid_enabled"] = bool(value)
        save_json(CONFIG_PATH, cfg)
        try:
            os.chmod(CONFIG_PATH, 0o600)
        except OSError:
            pass
    return bool(value)


def gate_check(reg, model, fam, approval_topic, state, tier=None,
               caller_ws=None, allow_self_approval=False):
    """Fail-closed gate for paid/gated models."""
    gated = (fam == "gemini-pro") or (tier in ("gated", "paid"))
    for m in (reg.get("gemini") or {}).get("models") or []:
        if not isinstance(m, dict):
            continue
        if (m.get("name") or "").replace("models/", "") == model \
                and m.get("tier") in ("gated", "paid"):
            gated = True
    if not gated:
        return True, 0, ""
    if not paid_enabled():
        return False, 4, ("paid models are disabled (shared toggle defaults off; "
                          "enable from the Router Dashboard or: router.py paid enable)")
    if not reg.get("billing_active"):
        return False, 4, ("gated/paid model but registry billing_active=false; verify the "
                          "paid tier at aistudio.google.com/rate-limit, then set "
                          "billing_active=true")
    if not approval_topic:
        return False, 5, ("gated/paid model requires --approval-topic naming a recorded "
                          "poll: router.py decision --topic T --approves N --denies M "
                          "(N>=2 and N>M, today)")
    topic = approval_topic.strip().lower()
    day = state.get("days", {}).get(pacific_today(), {"decisions": []})
    polls = [d for d in day.get("decisions", [])
             if isinstance(d, dict) and (d.get("topic") or "").strip().lower() == topic]
    if not polls:
        return False, 5, "no poll recorded today for topic '%s'" % approval_topic
    last = polls[-1]
    a, dn = last.get("approves", 0), last.get("denies", 0)
    if not (isinstance(a, int) and isinstance(dn, int) and a >= 2 and dn >= 0 and a > dn):
        return False, 5, ("latest poll for '%s' does not approve (need >=2 approves, "
                          "0+ denies, majority)" % approval_topic)
    poll_ws = last.get("ws")
    if caller_ws and poll_ws == caller_ws and not allow_self_approval:
        return False, 5, ("approval poll for '%s' was recorded by the same workspace "
                          "('%s'); record it from a separate workspace or pass "
                          "--allow-self-approval" % (approval_topic, caller_ws))
    return True, 0, ""


# ---------- response cache ----------

def cache_path(key):
    """Cache files are named by an opaque digest. Refuse anything else so a
    caller can never traverse out of CACHE_DIR."""
    if not re.fullmatch(r"[A-Za-z0-9_-]{8,96}", str(key or "")):
        raise ValueError("cache key must be an opaque token, got %r" % (key,))
    return os.path.join(CACHE_DIR, key + ".json")


def cache_get(key, ttl_s):
    d = load_json(cache_path(key), None)
    if not isinstance(d, dict):
        return None
    try:
        age = (datetime.now(PACIFIC) - datetime.fromisoformat(d["ts"])).total_seconds()
    except (KeyError, TypeError, ValueError):
        return None
    return d if age <= ttl_s else None


def cache_put(key, entry):
    save_json(cache_path(key), entry)


# ---------- idempotency journal ----------

def load_idem():
    d = load_json(IDEM_PATH, {"version": 1, "items": {}})
    if not isinstance(d, dict) or not isinstance(d.get("items"), dict):
        d = {"version": 1, "items": {}}
    return d


def save_idem(d):
    save_json(IDEM_PATH, d)


def idem_begin(key, ttl_s, ws, model):
    """Atomically register an idempotency key before any provider I/O.

    Returns ("hit", item) | ("pending", item) | ("acquired", item).
    """
    with state_lock():
        d = load_idem()
        items = d["items"]
        now = datetime.now(PACIFIC)
        for k, it in list(items.items()):
            try:
                age = (now - datetime.fromisoformat(it.get("ts", ""))).total_seconds()
            except (TypeError, ValueError):
                age = ttl_s + 1
            status = it.get("status")
            if status == "succeeded" and age > ttl_s:
                del items[k]
            elif status == "pending" and age > IDEM_PENDING_SECONDS:
                del items[k]
        it = items.get(key)
        if it:
            try:
                age = (now - datetime.fromisoformat(it.get("ts", ""))).total_seconds()
            except (TypeError, ValueError):
                age = ttl_s + 1
            if it.get("status") == "succeeded" and age <= ttl_s:
                return "hit", it
            if it.get("status") in ("pending", "unknown") \
                    and age <= IDEM_PENDING_SECONDS:
                return "pending", it
        it = {"status": "pending", "ts": now.isoformat(), "ws": ws,
              "model": model}
        items[key] = it
        save_idem(d)
        return "acquired", it


def idem_finish(key, status, cache_key=None, note=""):
    with state_lock():
        d = load_idem()
        it = d["items"].get(key)
        if it:
            it["status"] = status
            it["ts"] = now_iso()
            if cache_key:
                it["cache_key"] = cache_key
            if note:
                it["note"] = note[:200]
            save_idem(d)


def request_cache_key(model, prompt, system, max_out, thinking):
    blob = json.dumps({"m": model, "p": prompt, "s": system,
                       "o": max_out, "t": thinking}, sort_keys=True)
    return "req-" + hashlib.sha256(blob.encode("utf-8")).hexdigest()


# ---------- commands: registry views ----------

def cmd_list(args):
    try:
        sync_local_inventory()
        sync_llamaswap_inventory()
    except Exception:  # noqa: BLE001 - listing must still work
        pass
    reg = load_registry_strict()
    state = load_state()
    rt = load_runtime()
    blacklisted = blacklist_models(rt)
    excluded = excluded_devices(reg)
    rows = []
    live_local = _live_local_models(reg)
    for provider in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap", "copilot"):
        for m in (reg.get(provider) or {}).get("models", []):
            # Check selectability per model: `m` is the current model here, not a
            # stale leftover from the previous provider (which made open-net
            # silently un-routable whenever the last non-open-net model lacked a
            # key). Open-net models without a key stay hidden.
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            ident = m.get("name") or m.get("id")
            # Blacklist is a routing gate, not a UI filter: the user may still
            # choose a blacklisted model manually in chat. Keep it listed and
            # flag it `manual_only` so the picker stays complete while
            # dispatch/queue/autoswitch keep refusing it.
            manual_only = canonical_model(ident) in blacklisted
            if m.get("tier") in ("paid", "gated") and not paid_enabled() \
                    and not getattr(args, "all", False):
                continue
            if provider == "lmstudio-local" and not getattr(args, "all", False):
                if model_excluded(m, excluded):
                    continue
                if not _local_model_live(m, live_local):
                    continue
            # Sensitive mode never advertises a WAN model (explicit requests
            # are refused with a privacy error instead of a silent omission).
            if sensitive_mode() and not _sensitive_allows(provider, m):
                continue
            server = (_llamaswap_server_by_id(m.get("server"))
                      if provider == "llamaswap" else None)
            cls = model_class(provider, m, server)
            # `--provider` accepts either a registry family (open-net,
            # llamaswap, ...) or a per-provider class (huggingface, gemini,
            # openrouter, ...): every provider is addressable the same way.
            if args.provider and provider != args.provider \
                    and cls != args.provider:
                continue
            if args.tier and m.get("tier") != args.tier:
                continue
            if args.name and args.name.lower() not in ident.lower():
                continue
            fam = m.get("family") or family_of(ident)
            lim = effective_limits(reg, fam) if provider == "gemini" else {}
            head = None
            if lim.get("rpd"):
                used = day_family(state, pacific_today(), fam)["requests"]
                head = "%d/%d rpd" % (used, lim["rpd"])
            elif lim.get("rpd") == 0:
                head = "paid-only"
            rows.append((provider, m, fam, head, cls, manual_only))
    if args.json:
        print(json.dumps([{"provider": p, "model": m, "family": f, "quota_today": h,
                           "class": c, "manual_only": mo}
                          for p, m, f, h, c, mo in rows], indent=2))
        return 0
    for provider, m, fam, head, _cls, manual_only in rows:
        q = ("  [quota %s]" % head) if head else ""
        note = ("  — %s" % m["note"]) if m.get("note") else ""
        gate = "  [manual only: not dispatched]" if manual_only else ""
        print("%-15s %-8s %-62s (%s)%s%s%s"
              % (provider, m.get("tier", "?"), m.get("name") or m.get("id"), fam, q, note, gate))
    print("\n%d models. Policy: free first; lmstudio-cloud use freely; "
          "gemini-pro only with approval poll." % len(rows))
    return 0


def cmd_connector_status(args):
    """Uniform per-provider availability snapshot for the app's status bar."""
    reg = load_registry_strict()
    key = load_api_key()
    gem = reg.get("gemini") or {}
    cloud = reg.get("lmstudio-cloud") or {}
    probe = load_json(OPEN_NET_PROBE_PATH, {})
    results = probe.get("results") or {}
    ok, auth, other = [], [], {}
    if isinstance(results, dict):
        for endpoint, value in results.items():
            kind = (value or {}).get("kind")
            if kind == "ok":
                ok.append(endpoint)
            elif kind == "auth":
                auth.append(endpoint)
            else:
                other[endpoint] = kind
    open_on = open_net_enabled()
    counts = {}
    for family in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                   "llamaswap", "copilot"):
        for m in (reg.get(family) or {}).get("models", []) or []:
            if not isinstance(m, dict):
                continue
            server = (_llamaswap_server_by_id(m.get("server"))
                      if family == "llamaswap" else None)
            cls = model_class(family, m, server)
            counts[cls] = counts.get(cls, 0) + 1
    gem_models = len(gem.get("models") or [])
    cloud_models = len(cloud.get("models") or [])
    cop = reg.get("copilot") or {}
    cop_models = len(cop.get("models") or [])
    cop_catalog = load_copilot_catalog()
    cop_configured = _copilot_configured()
    # One row per provider, same shape for every provider: the bottom strip
    # renders these directly instead of special-casing HF, Gemini, or a
    # catch-all "provider" class.
    providers = [
        {"id": "local", "name": "Local", "class": "local", "kind": "local",
         "configured": True, "has_key": True, "enabled": True,
         "models": counts.get("local", 0), "available": True},
        {"id": "lan", "name": "LAN", "class": "lan", "kind": "lan",
         "configured": True, "has_key": True, "enabled": True,
         "models": counts.get("lan", 0), "available": True},
        {"id": "gemini", "name": "Gemini", "class": "gemini", "kind": "api",
         "configured": bool(key), "has_key": bool(key), "enabled": True,
         "probe": "ok" if key else "auth", "models": gem_models,
         "available": bool(key and gem_models),
         "billing": bool(reg.get("billing_active"))},
        {"id": "lmstudio-cloud", "name": "LM Studio Cloud",
         "class": "lmstudio-cloud", "kind": "hosted",
         "configured": cloud_models > 0, "has_key": False, "enabled": True,
         "models": cloud_models, "available": cloud_models > 0},
        {"id": "copilot", "name": "GitHub Copilot", "class": "copilot",
         "kind": "api", "configured": cop_configured,
         "has_key": cop_configured, "enabled": True,
         "probe": cop_catalog.get("kind") if cop_catalog else None,
         "models": cop_models, "available": cop_models > 0},
    ]
    for ep in open_net_endpoints(reg):
        eid = (ep.get("id") or "").strip()
        if not eid:
            continue
        kind = (results.get(eid) or {}).get("kind")
        has_key = bool(_open_net_key(ep))
        model_count = counts.get(eid, 0)
        providers.append({
            "id": eid,
            "name": ep.get("name") or provider_label(eid),
            "class": eid,
            "kind": "api",
            "configured": has_key,
            "has_key": has_key,
            "enabled": open_on,
            "probe": kind,
            "models": model_count,
            "available": bool(open_on and has_key and model_count > 0),
            "base_url": ep.get("base_url"),
        })
    probe_age = open_net_probe_age_seconds()
    out = {
        "schema": 2,
        "providers": providers,
        "gemini": {"key": bool(key), "models": gem_models,
                   "billing": bool(reg.get("billing_active"))},
        "lmstudio-cloud": {"models": cloud_models},
        "open-net": {"ok": sorted(ok), "auth": sorted(auth), "other": other,
                     "fetched": probe.get("fetched"), "enabled": open_on,
                     "stale": probe_age is None or probe_age > OPEN_NET_PROBE_TTL_SECONDS,
                     "age_s": round(probe_age, 1) if probe_age is not None else None},
    }
    if args.json:
        print(json.dumps(out, indent=2))
    else:
        print("Providers: " + " · ".join(
            "%s %s%s" % (p["name"], "ok" if p["available"] else "off",
                          " (%d)" % p["models"] if p.get("models") else "")
            for p in providers))
    return 0


def cmd_status(args):
    reg = load_registry_strict()
    state = load_state()
    rt = load_runtime()
    rf = load_reservations()
    today = pacific_today()
    day = state.get("days", {}).get(today, {"families": {}, "decisions": []})
    families = {}
    bounds = bounds_config()
    configured = reg.get("quota_limits") or {}
    for fam in sorted(set(list(configured.keys())
                          + list(day.get("families", {}).keys()))):
        if fam.startswith("_"):
            continue
        fe = day["families"].get(fam, {})
        # Only families with a configured quota entry get limits. Previously
        # every family without one (copilot, open-net) inherited the generic
        # {"rpm": 5, "rpd": 20} fallback and the dashboard showed a made-up
        # "/ 20" daily allowance for it.
        has_quota = isinstance(configured.get(fam), dict)
        lim = effective_limits(reg, fam) if has_quota else {}
        rpd = lim.get("rpd")
        tpd = lim.get("tpd_input")
        reqs = int(fe.get("requests", 0))
        in_tok = int(fe.get("input_tokens", 0))
        families[fam] = {
            "requests": reqs,
            "input_tokens": in_tok,
            "output_tokens": int(fe.get("output_tokens", 0)),
            "rpd": rpd,
            "percent": (100 * reqs // rpd) if rpd else None,
            "tpd_input": tpd,
            "input_percent": (100 * in_tok // tpd) if tpd else None,
            "daily_token_cap_enabled": _family_daily_token_cap_enabled(
                bounds, fam, fe),
            "quota_configured": has_quota,
            "cache_hits": fe.get("cache_hits", 0),
        }
    bl = rt.get("blacklist", [])
    recent = rt.get("running", [])[-10:]
    ws_agg = {}
    for u in day.get("families", {}).values():
        for w, c in (u.get("by_ws") or {}).items():
            a = ws_agg.setdefault(w, {"requests": 0, "in": 0, "out": 0})
            a["requests"] += c.get("requests", 0)
            a["in"] += c.get("in", 0)
            a["out"] += c.get("out", 0)
    feed = load_json(ACTIVITY_PATH, [])
    ot = open_tasks(load_tasks())
    items = rf.get("items", {})
    pend = sum(1 for i in items.values() if i.get("status") == "pending")
    unk = sum(1 for i in items.values() if i.get("status") == "unknown")

    if args.json:
        print(json.dumps({
            "schema": 1, "date": today,
            "workspace": args.workspace or workspace_label(),
            "gemini_key_present": load_api_key() is not None,
            "paid_enabled": paid_enabled(),
            "billing_active": bool(reg.get("billing_active")),
            "gemini_pro_disabled": ((reg.get("quota_limits") or {})
                                    .get("gemini-pro", {}).get("rpd") == 0),
            "daily_token_caps": daily_token_caps_snapshot(bounds),
            "families": families,
            "decisions": day.get("decisions", []),
            "blacklist": bl,
            "running": recent,
            "workspaces": ws_agg,
            "activity": feed[-10:],
            "open_tasks": ot,
            "reservations": {"pending": pend, "unknown": unk},
            "queue": queue_summary(),
            "circuits": circuit_snapshot(),
            "lan_peers": lan_peer_status_summary(),
        }, indent=2))
        return 0

    print("Quota status — %s (Pacific; resets midnight PT)" % today)
    if load_api_key() is None:
        print("  WARNING: no Gemini API key (GEMINI_API_KEY or config.json)")
    for fam, f in families.items():
        line = "  %-20s requests=%-5d in_tok=%-9d out_tok=%-8d" % (
            fam, f["requests"], f["input_tokens"], f["output_tokens"])
        if f["rpd"]:
            line += "  limit_rpd=%s (%d%%)" % (f["rpd"], f["percent"])
        if f["tpd_input"]:
            line += "  limit_tpd_in=%s (%d%%)" % (f["tpd_input"],
                                                    f["input_percent"])
        if f["cache_hits"]:
            line += "  cache_hits=%d" % f["cache_hits"]
        print(line)
    for d in day.get("decisions", []):
        print("  decision: %s" % json.dumps(d))
    if bl:
        print("Blacklisted (workspace-self, not selectable):")
        for b in bl:
            print("  %s  ws=%s" % (b.get("model"), b.get("workspace", "")))
    if recent:
        print("Recently noted running models:")
        for r in recent:
            print("  %s [%s] on %s @ %s" % (r.get("model"), r.get("state"),
                                            r.get("device", "?"), r.get("ts")))
    if ws_agg:
        print("Workspaces active today (this workspace: %s):"
              % (args.workspace or workspace_label()))
        for w in sorted(ws_agg):
            a = ws_agg[w]
            print("  %-28s req=%-4d tok(in/out)=%d/%d"
                  % (w, a["requests"], a["in"], a["out"]))
    if feed:
        print("Recent cross-workspace activity:")
        for e in feed[-10:]:
            print("  %s [%s] %s%s"
                  % ((e.get("ts") or "")[:19], e.get("ws", "?"), e.get("event", ""),
                     (" — " + e["task"]) if e.get("task") else ""))
    if ot:
        print("Open tasks (started, not finished):")
        for e in ot:
            print("  %s — %s (model=%s since %s, id=%s)"
                  % (e.get("ws", "?"), (e.get("task") or "?")[:80],
                     e.get("model") or "-", (e.get("started") or "")[:19], e.get("id")))
    if pend or unk:
        print("Reservations: %d pending, %d unknown (see reservations.json; "
              "'compact' reconciles stale pendings)" % (pend, unk))
    q = queue_summary()
    if q.get("total"):
        print("Queue: %d queued, %d running, %d succeeded, %d failed, %d cancelled"
              % (q["queued"], q["running"], q["succeeded"], q["failed"],
                 q["cancelled"]))
    circuits = circuit_snapshot()
    if circuits:
        print("Open circuits: %s" % ", ".join(sorted(circuits)))
    lan_peers = lan_peer_status_summary()
    if lan_peers.get("peers"):
        print("LAN dispatcher nodes: " + ", ".join(
            "%s (%d models)" % (p.get("name") or "?", p.get("models") or 0)
            for p in lan_peers["peers"]))
    return 0


def _dispatcher_version():
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "VERSION")) as f:
            return f.read().strip()
    except OSError:
        return "unknown"



def _is_private_host(host):
    """Loopback, RFC1918, link-local, and Bonjour names count as LAN."""
    h = (host or "").strip().lower()
    if not h:
        return False
    if h in ("localhost", "::1", "[::1]") or h.startswith("127."):
        return True
    if ":" in h:
        # IPv6: link-local (fe80::/10) and unique-local (fc00::/7) are LAN;
        # everything else with a colon is a global address.
        bare = h.strip("[]")
        return bare.startswith(("fe8", "fe9", "fea", "feb", "fc", "fd"))
    if h.endswith(".local") or h.endswith(".lan"):
        return True
    try:
        parts = [int(x) for x in h.split(".")]
    except ValueError:
        return False
    if len(parts) != 4:
        return False
    if parts[0] == 10 or (parts[0] == 192 and parts[1] == 168):
        return True
    if parts[0] == 172 and 16 <= parts[1] <= 31:
        return True
    return parts[0] == 169 and parts[1] == 254


PROVIDER_CLASS_LABELS = {
    "local": "Local",
    "lan": "LAN",
    "gemini": "Gemini",
    "copilot": "GitHub Copilot",
    "lmstudio-cloud": "LM Studio Cloud",
    "huggingface": "HF",
    "openrouter": "OpenRouter",
    "nvidia": "NVIDIA",
    "groq": "Groq",
    "cerebras": "Cerebras",
    "together": "Together",
    "mistral": "Mistral",
    "deepinfra": "DeepInfra",
    "github": "GitHub",
    "llamaswap": "llama-swap",
    "provider": "Provider",
}
PROVIDER_CLASS_ORDER = (
    "local", "lan", "gemini", "copilot", "lmstudio-cloud", "huggingface",
    "openrouter", "nvidia", "groq", "cerebras", "together", "mistral",
    "deepinfra", "github", "llamaswap", "provider",
)


def provider_label(provider_id):
    return PROVIDER_CLASS_LABELS.get(
        provider_id, (provider_id or "provider").replace("-", " ").title())


def _entry_link_device(entry):
    """Device id for an LM Link model entry ("" when it is a local model).

    The id carries the identity (`local:<device>:<model>`); the `device` field
    is only the human label, so it cannot be compared with a link client id.
    """
    tagged = str((entry or {}).get("device_id") or "").strip()
    if tagged:
        return tagged
    ident = str((entry or {}).get("id") or "")
    if ident.startswith("local:") and ident.count(":") >= 2:
        device = ident.split(":", 2)[1].strip()
        return "" if device.lower() == "local" else device
    device = str((entry or {}).get("device") or "").strip()
    return "" if device.lower() in ("", "local") else device


def model_class(provider, m, server=None):
    """One taxonomy for every surface: one class per provider.

    Local and LAN describe your own hardware; every hosted API gets its own
    class (gemini, lmstudio-cloud, huggingface, openrouter, nvidia, groq, ...).
    Open-network endpoints are not lumped together and none is singled out —
    every provider has the same standing in listing, dispatch, accounting and
    the bottom-bar indicators. Host privacy decides LAN vs the public fallback,
    so a public-IP box is honestly not LAN.
    """
    if provider == "gemini":
        return "gemini"
    if provider == "lmstudio-cloud":
        return "lmstudio-cloud"
    if provider == "lmstudio-local":
        device = _entry_link_device(m)
        if device:
            # An LM Link peer is reached through LM Studio's relay, which can
            # traverse the internet: it belongs with the cloud class, not LAN.
            return "lmstudio-cloud"
        return "lan" if (m.get("privacy") or "").lower() == "remote" else "local"
    if provider == "open-net":
        return (m.get("endpoint") or "").strip() or "provider"
    if provider == "copilot":
        return "copilot"
    if provider == "llamaswap":
        url = ""
        if server:
            url = server.get("url") or server.get("base_url") or ""
        host = url.split("//")[-1].split("/")[0].split(":")[0]
        return "lan" if _is_private_host(host) else "llamaswap"
    return "provider"



def _live_local_models(reg=None):
    """api_model names this Mac can actually serve right now.

    The registry also carries models from LM Link peers that were connected
    when it was written. A disconnected peer cannot serve one, and the server
    answers a bare 400 "Invalid model identifier" — which reads like a broken
    model rather than an absent device.

    The `lms ls` overlay is the live truth, but only when it demonstrably
    describes the same registry: an inventory that shares no model with the
    registry is describing another world (a fixture or a temporary home), and
    pruning against it would delete models this machine really has."""
    inv = load_json(os.path.join(STATE_DIR, "local_inventory.json"), {})
    gen = inv.get("generated")
    if not gen:
        return None
    try:
        stamped = datetime.fromisoformat(gen)
        age = (datetime.now(stamped.tzinfo) - stamped).total_seconds()
    except (TypeError, ValueError):
        return None
    if age > 600:
        return None
    entries = [e for e in (inv.get("entries") or []) if e.get("api_model")]
    names = {str(e.get("api_model")).strip() for e in entries}
    if not names:
        # A sync writes `verified` only after `lms ls` answered: an empty entry
        # list then means LM Studio has no chat LLM installed/loaded (e.g. only
        # embedding models). Trust the empty set instead of failing open onto
        # registry models that are not there — that made every job waste a
        # guaranteed http_400 attempt before autoswitch. Hand-written fixtures
        # (no `verified`) keep the historical fail-open.
        return set() if inv.get("verified") else None
    if reg is not None:
        registry_names = {str(m.get("api_model") or "").strip()
                          for m in (reg.get("lmstudio-local") or {}).get("models", [])}
        registry_names.discard("")
        if registry_names and not (registry_names & names):
            return None      # inventory describes a different machine
    return names


def _local_model_live(entry, live):
    """False when a local entry names a model no connected device serves."""
    if live is None:
        return True
    api = str(entry.get("api_model") or "").strip()
    if not api:
        ident = str(entry.get("id") or entry.get("name") or "")
        api = ident.split(":", 1)[-1]
    return api in live


def _model_manifest_entry(reg, state, rt, provider, m, excluded,
                          bounds=None):
    if bounds is None:
        bounds = bounds_config()
    ident = m.get("name") or m.get("id")
    fam = m.get("family") or family_of(ident)
    tier = m.get("tier", "free")
    caps = dict(m.get("capabilities") or {"text": True})
    cap_sources = dict(m.get("capability_sources") or {})
    for _cap in ("vision", "tools", "json"):
        _learned = learned_capability(ident, _cap)
        if _learned is not None:
            caps[_cap] = _learned
            cap_sources[_cap] = "measured"
    blacklisted = blacklist_models(rt)
    circuit = circuit_open(ident)
    reasons = []
    if canonical_model(ident) in blacklisted:
        reasons.append("blacklisted")
    if circuit:
        reasons.append("circuit_open")
    if provider == "lmstudio-local" and model_excluded(m, excluded):
        reasons.append("excluded_device")
    if tier in ("paid", "gated") and not paid_enabled():
        reasons.append("paid_disabled")
    quota_today = None
    if provider == "gemini":
        eff = effective_limits(reg, fam)
        used = day_family(state, pacific_today(), fam)["requests"]
        rpd = eff.get("rpd")
        used_tok = int(day_family(state, pacific_today(), fam)
                       .get("input_tokens") or 0)
        tpd = eff.get("tpd_input")
        cap_on = daily_token_cap_enabled(bounds, fam, "gemini")
        quota_today = {"requests": used, "rpd": rpd,
                       "input_tokens": used_tok, "tpd_input": tpd,
                       "daily_token_cap_enabled": cap_on}
        if rpd == 0:
            reasons.append("zero_quota")
        elif rpd is not None and used >= rpd:
            reasons.append("daily_quota_exhausted")
        elif cap_on and tpd is not None and int(used_tok) >= int(tpd):
            reasons.append("daily_token_quota_exhausted")
    price = price_for(reg, ident, fam) or {}
    return {
        "id": ident, "provider": m.get("provider") or provider,
        "device": m.get("device"), "served_by": m.get("served_by"),
        # llama-swap needs its server to know whether the box is on the LAN;
        # without it a private host was classified as a provider (WAN), which
        # also made the privacy rule refuse material that was actually local.
        "class": model_class(provider, m,
                             _llamaswap_server_by_id(m.get("server"))
                             if provider == "llamaswap" else None),
        "family": fam, "tier": tier,
        "kind": m.get("kind", "chat"),
        "context": m.get("context"),
        "capabilities": caps,
        "capability_sources": cap_sources or None,
        "speed": m.get("speed", "balanced"),
        "strengths": m.get("strengths", []),
        "privacy": m.get("privacy", "hosted"),
        "max_concurrency": m.get("max_concurrency"),
        "pricing": {"in_per_mtok": price.get("in_per_mtok"),
                    "out_per_mtok": price.get("out_per_mtok"),
                    "cached_in_per_mtok": price.get("cached_in_per_mtok")},
        "quota_today": quota_today,
        "available": not reasons,
        "unavailable_reasons": reasons,
    }


def dispatcher_manifest(reg=None, state=None, rt=None):
    reg = reg or load_registry_strict()
    state = state or load_state()
    rt = rt or load_runtime()
    excluded = excluded_devices(reg)
    bounds = bounds_config()
    models = []
    live_local = _live_local_models(reg)
    for provider in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap", "copilot"):
        for m in (reg.get(provider) or {}).get("models", []):
            # Check selectability per model: `m` is the current model here, not a
            # stale leftover from the previous provider (which made open-net
            # silently un-routable whenever the last non-open-net model lacked a
            # key). Open-net models without a key stay hidden.
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            # Never offer a model no connected device serves: dispatch would
            # hand back an id the server answers with 400.
            if provider == "lmstudio-local" and not _local_model_live(m, live_local):
                continue
            models.append(_model_manifest_entry(reg, state, rt, provider, m,
                                                excluded, bounds))
    return {
        "schema": 1,
        "protocol": "dispatcher",
        "dispatcher_version": _dispatcher_version(),
        "policies": reg.get("policy_modes") or {},
        "task_classes": ["chat", "code", "vision", "extraction",
                         "summarization", "research"],
        "needs": ["vision", "tools", "json", "long-context"],
        "gateway": {
            # Every dispatched model is executed by the dispatcher itself.
            # `call` speaks the Gemini API; `openai-call` speaks the OpenAI
            # chat API and resolves its endpoint per model from the registry
            # (LM Studio local/cloud, llama-swap servers, open-network
            # endpoints). No provider is pinned to LM Studio's adapter, and a
            # primary agent that already has its own client for a provider may
            # use it instead of the dispatcher's subcommand.
            "execution": {"gemini": "call", "default": "openai-call"},
            "queue": ["call", "openai-call"],
            "managed_http": ["gemini-interactions"],
            "optional": ["lmstudio-session"],
        },
        "limits": {
            "billing_active": bool(reg.get("billing_active")),
            "gemini_pro_disabled": ((reg.get("quota_limits") or {})
                                    .get("gemini-pro", {}).get("rpd") == 0),
            "excluded_devices": sorted({(r["identifier"] or r["name_pattern"])
                                         for r in excluded
                                         if r["identifier"] or r["name_pattern"]}),
            "blacklisted": [b.get("model") for b in rt.get("blacklist", [])],
        },
        "queue": queue_summary(),
        "models": models,
    }


def _manifest_prompt(manifest, selected_model=None):
    """Compact protocol prompt. It is paid for on every request, so it carries
    only what the model needs to delegate: no model catalog (the dispatcher
    chooses), no prose restating the tool schemas."""
    q = manifest.get("queue") or {}
    limits = manifest["limits"]
    lines = [
        "## cowcat.ai dispatcher protocol",
        "Dispatcher picks models and queues work; you own the plan.",
        "- Match verbosity to the task: brief for simple questions; while working, say in a line what you are doing, what came back and what is next so the user can follow along.",
        "- Hand off: dispatcher_interact {\"tasks\":[...]} (<=8, returns ids). Code tasks default to no thinking; thinking_budget > 0 allows it.",
        "- Workers see only the prompt: no tools, shell or filesystem. Never tell a worker to open a path. For files use {\"path\":\"<file inside this workspace folder>\",\"instruction\":\"...\"} (<=256KB; raise max_prompt_chars, default 6000, max 100000) or {\"ref\":\"memory:<slug>\"}: dispatcher embeds it.",
        "- Collect: dispatcher_result {\"ids\":[...]}, dispatcher_inbox, "
        "dispatcher_jobs; dispatcher_cancel stops one.",
        "- Name the model that got delegated work; never discuss routing or models ",
        "for work you did not delegate.",
        "- Use the tool call; never print dispatcher JSON as text.",
        "Policies: " + ",".join(sorted(manifest.get("policies", {})))
        + ". Needs: " + ",".join(manifest["needs"])
        + ". Task classes: " + ",".join(manifest["task_classes"]) + ".",
        "Queue: %dq/%dr. Limits: billing=%s, gemini-pro-disabled=%s."
        % (q.get("queued", 0), q.get("running", 0),
           limits["billing_active"], limits["gemini_pro_disabled"]),
    ]
    return "\n".join(lines)


def cmd_capabilities(args):
    manifest = dispatcher_manifest()
    if getattr(args, "prompt", False):
        print(_manifest_prompt(manifest, getattr(args, "model", None)))
    elif getattr(args, "json", False):
        print(json.dumps(manifest, indent=2))
    else:
        print("Dispatcher protocol %s" % manifest["dispatcher_version"])
        print("Policies: " + ", ".join(sorted(manifest["policies"])))
        print("Models:")
        for m in manifest["models"]:
            print("  %-70s %-8s %s" % (m["id"], "available" if m["available"] else "blocked",
                                        ",".join(m.get("strengths") or [])))
    return 0


def cmd_blacklist(args):
    with state_lock():
        rt = load_runtime()
        bl = rt.setdefault("blacklist", [])
        if args.remove:
            before = len(bl)
            rt["blacklist"] = [b for b in bl if b.get("model") != args.model]
            save_runtime(rt)
            print("removed %d blacklist entr(ies) for %s"
                  % (before - len(rt["blacklist"]), args.model))
        elif args.add:
            if not args.model or not args.model.strip():
                fail(EXIT_FAIL, "blacklist", "--add requires --model")
            model = args.model.strip()
            if not any(b.get("model") == model for b in bl):
                bl.append({"model": model, "workspace": args.workspace or "",
                           "reason": args.reason or "workspace-self model",
                           "ts": now_iso()})
            save_runtime(rt)
            print("blacklisted %s (never selected for delegated tasks; manual chat allowed)" % model)
        else:
            if not bl:
                print("blacklist empty")
            for b in bl:
                print("  %-70s ws=%s reason=%s ts=%s"
                      % (b.get("model"), b.get("workspace", ""),
                         b.get("reason", ""), b.get("ts", "")))
    return 0


def cmd_note_running(args):
    with state_lock():
        rt = load_runtime()
        run = rt.setdefault("running", [])
        run.append({"model": args.model, "device": args.device or "",
                    "state": args.state, "ts": now_iso()})
        rt["running"] = run[-100:]
        save_runtime(rt)
    print("noted running model: %s [%s] on %s"
          % (args.model, args.state, args.device or "unknown-device"))
    return 0


# ---------- commands: Gemini call ----------

def _emit_cached(args, cached, fam, ws):
    reply = cached.get("reply", "")
    actual_fam = cached.get("family") or fam
    record_cache_hit(actual_fam, ws)
    if args.json:
        print(json.dumps({"model": cached.get("model_version"),
                          "family": actual_fam, "requested_family": fam,
                          "reply": reply, "cached": True,
                          "cost_usd": 0.0, "notional_usd": 0.0}, indent=2))
    else:
        print(reply)
    return 0


def _classify_http(status, body, retry_after=None):
    """Classify an HTTP failure as retryable ("transient") or final.

    Gemini encodes quota windows in prose and structured details. Parse what we
    can and fail closed on an unrecognized 429 rather than retry-burning quota.
    """
    if status in (400, 401, 403, 404):
        return "definite"
    if status == 429:
        low = body.lower()
        daily = any(k in low for k in (
            "per day", "per_day", "daily", "requests_per_model_per_day",
            "requests per day", "rpd"))
        minute = any(k in low for k in (
            "per minute", "per_minute", "per-minute", "tokens per minute",
            "input_token_count", "output_token_count", "tpm", "rpm",
            "retry in", "retry_after"))
        if daily and not minute:
            return "definite"
        if minute:
            return "transient"
        return "transient" if retry_after else "definite"
    if 500 <= status <= 599:
        return "transient"
    return "definite"


def _install_termination_handler():
    """Convert SIGTERM from a cancelled Swift stream into KeyboardInterrupt so
    the reservation is settled as unknown instead of left pending."""
    def _term(signum, frame):
        raise KeyboardInterrupt()
    try:
        signal.signal(signal.SIGTERM, _term)
    except (ValueError, OSError):
        pass


def _bump_attempts(rid):
    with state_lock():
        rf = load_reservations()
        item = rf["items"].get(rid)
        if item:
            item["attempts"] = item.get("attempts", 0) + 1
            save_reservations(rf)


def _backoff_delay(attempt, retry_after, max_backoff):
    if retry_after:
        try:
            return min(float(retry_after), max_backoff)
        except (TypeError, ValueError):
            pass
    return min(max_backoff, (2 ** attempt) + random.uniform(0, 0.5))


def _retry_after_seconds(retry_after_header, body):
    """Seconds to wait before retrying a transient 429/5xx response.

    Prefers the Retry-After header, then the delay Google includes in the
    error details (`"retryDelay": "9s"`) or prose ("Please retry in 9.5s").
    A parsed hint must not shorten the wait below half a second.
    """
    if retry_after_header:
        try:
            return max(0.5, float(retry_after_header))
        except (TypeError, ValueError):
            pass
    if body:
        m = re.search(r'"retryDelay"\s*:\s*"(\d+(?:\.\d+)?)s"', body) \
            or re.search(r'retry (?:in|after) (\d+(?:\.\d+)?)\s*s', body, re.I)
        if m:
            try:
                return max(0.5, float(m.group(1)))
            except ValueError:
                pass
    return None


# ---------------------------------------------------------------- mobile ---

# Mobile mode: the caller is a phone over SSH. Speed and tokens first.
MOBILE_OUTPUT_TOKENS = 700
MOBILE_INSTRUCTION = (
    "Mobile mode: the user is on a phone over SSH. Be fast and economical. "
    "Lead with the answer, then at most a few short lines. Plain ASCII; no "
    "markdown, tables, headings or preamble. Prefer one command over several, "
    "and skip explanation that does not change what the user does next."
)


def apply_gemini_generation_limits(body, model, max_output_tokens=None,
                                   thinking_budget=None):
    """Merge CLI output/thinking caps into a Gemini body in place.

    Both the prompt-built path and the full-JSON `--body-file` path use this,
    so callers that send a body (title scans, research, approval review) keep
    their `--max-output-tokens` / `--thinking-budget` caps instead of silently
    losing them. Providers that reject thinkingBudget 0 are respected.
    """
    gc = body.get("generationConfig")
    if not isinstance(gc, dict):
        gc = {}
        body["generationConfig"] = gc
    if max_output_tokens is not None:
        gc["maxOutputTokens"] = int(max_output_tokens)
    if thinking_budget is not None and not (
            thinking_budget <= 0 and not gemini_allows_zero_thinking(model)):
        tc = gc.get("thinkingConfig")
        if not isinstance(tc, dict):
            tc = {}
            gc["thinkingConfig"] = tc
        tc["thinkingBudget"] = int(thinking_budget)
    if not gc:
        body.pop("generationConfig", None)
    return body


def _apply_mobile_gemini(body):
    """Cap a Gemini request and add the terse-reply instruction in place."""
    gc = body.setdefault("generationConfig", {})
    gc.setdefault("maxOutputTokens", MOBILE_OUTPUT_TOKENS)
    parts = (body.get("systemInstruction") or {}).get("parts") or []
    text = "".join(p.get("text", "") for p in parts if isinstance(p, dict))
    body["systemInstruction"] = {"parts": [
        {"text": (text + "\n\n" if text else "") + MOBILE_INSTRUCTION}]}
    return body


def is_local_or_lan_provider(provider, entry=None):
    """True for own-hardware routes: This Mac, LM Link, and llama-swap.

    These models have no default output-token cap: their server/context and
    stop conditions govern the reply. Hosted providers keep bounded defaults.
    """
    provider = (entry or {}).get("provider") or provider
    return provider in ("lmstudio-local", "llamaswap")


def mobile_mode(args=None, environment=None):
    """True when the caller is a phone session.

    Set COWCAT_AI_MOBILE_MODE=1 (the mobile client does this for every dispatcher
    subprocess) or pass --mobile. Anything else is desktop.
    """
    if getattr(args, "mobile", False):
        return True
    env = os.environ if environment is None else environment
    return (env.get("COWCAT_AI_MOBILE_MODE") or "").strip().lower() in (
        "1", "true", "yes", "on")


def _empty_reply_kind(reply, finish):
    """Name an empty answer so the queue can rotate instead of reporting success.

    Gemini reasoning models can stop on MAX_TOKENS while they are still thinking
    and emit no text at all. The OpenAI path already fails these; this keeps the
    Gemini path honest too."""
    if (reply or "").strip():
        return None
    if str(finish or "").upper() in ("MAX_TOKENS", "MAX_OUTPUT_TOKENS"):
        return "truncated"
    return "empty_reply"


def cmd_call(args):
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; cloud models are blocked (use an on-device model)",
             model=getattr(args, "model", None))
    reg = load_registry_strict()
    model = args.model.replace("models/", "")
    entry = None
    for m in (reg.get("gemini") or {}).get("models") or []:
        if isinstance(m, dict) and (m.get("name") or "").replace("models/", "") == model:
            entry = m
            break
    if entry is None:
        if model.startswith("open:"):
            fail(EXIT_POLICY, "wrong_verb",
                 "model '%s' is an open-net model; call it with openai-call "
                 "(router.py call only runs gemini models)" % model, model=model)
        if model.startswith("cloud:") or model.startswith("local:"):
            fail(EXIT_POLICY, "session_managed_model",
                 "model '%s' is session-managed; router.py call cannot execute it. "
                 "Use a LmStudio session, then record usage with log --session/--tokens"
                 % model, model=model)
        fail(EXIT_POLICY, "unknown_model",
             "model '%s' is not in the registry (gemini); add it or check the provider prefix" % model,
             model=model)
    fam = entry.get("family") or family_of(model)
    klass = model_class("gemini", entry)
    tier = entry.get("tier", "free")
    ws = args.workspace or workspace_label()
    explicit_budget, _ = explicit_thinking_budget(args)
    args.thinking_budget = explicit_budget

    # Build the request BEFORE admission (validation cannot leak quota).
    if getattr(args, "body_file", None):
        try:
            with open(args.body_file, "r", encoding="utf-8") as f:
                body = json.load(f)
        except (OSError, ValueError) as e:
            fail(EXIT_FAIL, "body_file", str(e))
        if not isinstance(body, dict):
            fail(EXIT_FAIL, "body_file", "body JSON must be an object")
    else:
        prompt = args.prompt
        if args.prompt_file:
            prompt = _read_text_file(args.prompt_file, "prompt_file")
        if not prompt:
            fail(EXIT_FAIL, "prompt", "Provide --prompt or --prompt-file.")
        # Master rule: a code prompt defaults to no thinking; an explicit
        # --thinking-budget/--no-thinking wins (flash-lite/Gemma cannot take 0).
        args.thinking_budget, _ = resolve_thinking_budget(
            explicit_budget, classify_task(prompt[:2000]))
        body = {"contents": [{"parts": [{"text": prompt}]}]}
        if args.system:
            body["systemInstruction"] = {"parts": [{"text": args.system}]}

    apply_gemini_generation_limits(body, model, args.max_output_tokens,
                                   args.thinking_budget)

    if mobile_mode(args):
        _apply_mobile_gemini(body)

    estimated_input = max(1, len(json.dumps(body)) // 4)

    # Fail closed if quota state was quarantined. A reset ledger can over-admit.
    gate_state = load_state()
    load_reservations()
    load_idem()
    bad = [os.path.basename(p) for p in CORRUPT_PATHS
           if os.path.basename(p) in ("usage.json", "reservations.json",
                                      "idempotency.json")]
    if bad and not args.allow_corrupt_reset:
        fail(EXIT_POLICY, "state_corrupt",
             "quota state was corrupt and has been quarantined; refusing admission "
             "(inspect state/, then rerun with --allow-corrupt-reset if intentional)",
             files=sorted(set(bad)))

    # Gate BEFORE cache: a cached paid reply must not bypass approval.
    ok, code, detail = gate_check(reg, model, fam, args.approval_topic, gate_state,
                                  tier=tier, caller_ws=ws,
                                  allow_self_approval=args.allow_self_approval)
    if not ok:
        fail(code, "gate", detail, model=model)

    key = load_api_key()
    if not key:
        fail(EXIT_FAIL, "api_key",
             "No Gemini API key (GEMINI_API_KEY env or config.json).")

    cache_target = None
    idem_key = None
    if args.idempotency_key:
        cache_target = "idem-" + hashlib.sha256(
            (model + "|" + ws + "|" + args.idempotency_key).encode()).hexdigest()
        idem_key = cache_target
        status, item = idem_begin(idem_key, args.idempotency_ttl, ws, model)
        if status == "hit":
            cached = cache_get(cache_target, args.idempotency_ttl)
            if cached:
                return _emit_cached(args, cached, fam, ws)
            fail(EXIT_CONFLICT, "idempotency",
                 "idempotency journal says succeeded but cache entry is missing",
                 key=args.idempotency_key)
        if status == "pending":
            if not args.wait:
                fail(EXIT_CONFLICT, "idempotency",
                     "an identical idempotent request is already in flight",
                     key=args.idempotency_key)
            deadline = time.time() + min(max(args.timeout, 30), 300)
            while time.time() < deadline:
                time.sleep(1.0)
                status, item = idem_begin(idem_key, args.idempotency_ttl, ws, model)
                if status == "hit":
                    cached = cache_get(cache_target, args.idempotency_ttl)
                    if cached:
                        return _emit_cached(args, cached, fam, ws)
                    break
                if status == "acquired":
                    break
            else:
                fail(EXIT_CONFLICT, "idempotency",
                     "timed out waiting for the in-flight idempotent request",
                     key=args.idempotency_key)
    elif args.cache_ttl:
        cache_target = request_cache_key(model, prompt, args.system,
                                         args.max_output_tokens,
                                         args.thinking_budget)
        cached = cache_get(cache_target, args.cache_ttl)
        if cached:
            return _emit_cached(args, cached, fam, ws)

    lim = effective_limits(reg, fam)

    # Admission refuses before anything is reserved, so a refusal can never
    # leak a pending reservation (which would later settle as unknown and burn
    # an RPD slot). Quota is checked first so its message (rate/token window)
    # wins over the coarser configured bounds.
    pre_ok, pre_reason, pre_retry = check_quota(
        load_state(), fam, lim, input_tokens=estimated_input, klass=klass)
    if not pre_ok and (pre_retry <= 0 or not args.wait):
        fail(EXIT_QUOTA, "quota", pre_reason, family=fam)
    enforce_bounds(fam, estimated_input, klass=klass)
    enforce_loop_guard(fam, request_fingerprint(fam, model, body))
    # Atomic admission: reserve under lock before any network I/O.
    rid = None
    for _ in range(5):
        with state_lock():
            st = load_state()
            rf = load_reservations()
            reconcile_stale_reservations(rf)
            okq, reason, retry_s = check_quota(st, fam, lim,
                                               input_tokens=estimated_input,
                                               klass=klass)
            if okq:
                fe = today_family(st, fam)
                ts = now_iso()
                fe["requests"] += 1
                fe.setdefault("call_times", []).append(ts)
                fe.setdefault("token_times", []).append(
                    {"ts": ts, "n": estimated_input})
                prune_call_times(fe)
                rid = "r%s%s" % (rf.get("next", 1), secrets.token_hex(2))
                rf["next"] = rf.get("next", 1) + 1
                rf["items"][rid] = {"id": rid, "family": fam, "model": model,
                                    "ws": ws, "day": pacific_today(), "started": ts,
                                    "status": "pending", "attempts": 0,
                                    "tier": tier, "token_ts": ts,
                                    "estimated_input_tokens": estimated_input}
                save_json(STATE_PATH, st)
                save_reservations(rf)
                break
        if retry_s <= 0 or not args.wait:
            if idem_key:
                idem_finish(idem_key, "failed", note="quota: %s" % reason)
            fail(EXIT_QUOTA, "quota", reason, family=fam)
        time.sleep(min(retry_s, 65.0))
    if rid is None:
        if idem_key:
            idem_finish(idem_key, "failed", note="quota: retries exhausted")
        fail(EXIT_QUOTA, "quota",
             "still over per-minute limit after retries", family=fam)

    _install_termination_handler()
    url = "%s/%s:generateContent" % (API_BASE, urllib.parse.quote(model))
    attempt = 0
    while True:
        req = urllib.request.Request(
            url, data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json", "x-goog-api-key": key})
        t0 = time.time()
        try:
            with _http_open(req, args.timeout) as resp:
                raw = resp.read().decode("utf-8")
            try:
                data = json.loads(raw)
            except ValueError:
                settle_unknown(rid, "malformed HTTP 200 body")
                if idem_key:
                    idem_finish(idem_key, "unknown", note="malformed response")
                fail(EXIT_FAIL, "bad_response", raw[:300], reservation=rid)
            break
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", errors="replace")[:800]
            retry_after = _retry_after_seconds(e.headers.get("Retry-After"),
                                               err_body)
            if _classify_http(e.code, err_body, retry_after) == "transient" \
                    and attempt < args.retries:
                attempt += 1
                _bump_attempts(rid)
                time.sleep(_backoff_delay(attempt, retry_after, args.max_backoff))
                continue
            settle_failed(rid, "HTTP %d" % e.code)
            if idem_key:
                idem_finish(idem_key, "failed", note="HTTP %d" % e.code)
            fail(EXIT_FAIL, "http_%d" % e.code, err_body, reservation=rid)
        except TimeoutError:
            settle_unknown(rid, "timeout: delivery uncertain")
            if idem_key:
                idem_finish(idem_key, "unknown", note="timeout")
            fail(EXIT_FAIL, "timeout",
                 "request may have been accepted; reservation kept as unknown",
                 reservation=rid)
        except urllib.error.URLError as e:
            reason_txt = str(getattr(e, "reason", e))
            low = reason_txt.lower()
            pre_delivery = any(k in low for k in
                               ("refused", "name or service", "nodename", "getaddrinfo"))
            if pre_delivery and attempt < args.retries:
                attempt += 1
                _bump_attempts(rid)
                time.sleep(_backoff_delay(attempt, None, args.max_backoff))
                continue
            if pre_delivery:
                settle_failed(rid, "connection failed pre-delivery")
                if idem_key:
                    idem_finish(idem_key, "failed", note="pre-delivery network error")
            else:
                settle_unknown(rid, "connection error: delivery uncertain")
                if idem_key:
                    idem_finish(idem_key, "unknown", note="ambiguous network error")
            fail(EXIT_FAIL, "network", reason_txt, reservation=rid)
        except Exception as e:  # noqa: BLE001 - ambiguous transport failure
            settle_unknown(rid, "exception: delivery uncertain")
            if idem_key:
                idem_finish(idem_key, "unknown", note="transport exception")
            fail(EXIT_FAIL, "exception", str(e), reservation=rid)
        except KeyboardInterrupt:
            settle_unknown(rid, "interrupted during request")
            if idem_key:
                idem_finish(idem_key, "unknown", note="interrupted")
            raise

    candidates = data.get("candidates") or []
    finish = candidates[0].get("finishReason") if candidates else None
    text_parts = []
    for cand in candidates:
        for part in (cand.get("content", {}) or {}).get("parts") or []:
            if isinstance(part, dict) and "text" in part:
                text_parts.append(part["text"])
    reply = "".join(text_parts)
    usage = data.get("usageMetadata", {}) or {}
    in_tok = int(usage.get("promptTokenCount") or 0)
    out_tok = int(usage.get("candidatesTokenCount") or 0)
    empty_kind = _empty_reply_kind(reply, finish)
    if empty_kind:
        settle_failed(rid, "provider returned no text (%s)" % empty_kind)
        if idem_key:
            idem_finish(idem_key, "failed", note=empty_kind)
        fail(EXIT_FAIL, empty_kind,
             "provider returned no message content"
             + (" (stopped at the output-token limit while reasoning)"
                if empty_kind == "truncated" else ""),
             finish_reason=finish,
             usage={"prompt_tokens": in_tok, "completion_tokens": out_tok})
    duration = round(time.time() - t0, 2)
    actual_model = data.get("modelVersion") or model
    actual_family = family_of(actual_model)
    if actual_family not in (reg.get("quota_limits") or {}) \
            or actual_family == "gemini-other":
        actual_family = fam
    price_model = actual_model if actual_family != fam else model
    cost_actual, cost_notional = compute_cost(reg, "gemini", price_model,
                                              actual_family, in_tok, out_tok)
    settle_success(rid, in_tok, out_tok, cost_actual, cost_notional,
                   duration, actual_model, actual_family=actual_family,
                   actual_model=actual_model)
    if cache_target:
        cache_put(cache_target, {"ts": now_iso(), "reply": reply, "usage": usage,
                                 "model_version": actual_model,
                                 "family": actual_family})
    if idem_key:
        idem_finish(idem_key, "succeeded", cache_target,
                    note="reconciled %s -> %s" % (fam, actual_family)
                    if actual_family != fam else "")
    truncated = str(finish or "").upper() in ("MAX_TOKENS", "MAX_OUTPUT_TOKENS")
    warnings = (["reply truncated at the output-token limit (%s)" % finish]
                if truncated else [])
    if args.json:
        print(json.dumps({"model": actual_model, "family": actual_family,
                          "requested_family": fam,
                          "reconciled": actual_family != fam,
                          "reply": reply, "usage": usage,
                          "thinking_budget": args.thinking_budget,
                          "finish_reason": finish, "duration_s": duration,
                          "tokens_in": usage.get("promptTokenCount"),
                          "tokens_out": usage.get("candidatesTokenCount"),
                          "paid": tier in ("paid", "gated"),
                          "truncated": truncated, "warnings": warnings,
                          "cost_usd": cost_actual, "notional_usd": cost_notional,
                          "reservation": rid}, indent=2))
    else:
        print(reply)
        for warning in warnings:
            print("warning: " + warning, file=sys.stderr)
    return 0


def _stream_status(message):
    """Emit one out-of-band SSE status frame on stdout.

    The cowcat.ai app shows `cowcatStatus` in its live status line while the
    router waits for a rolling quota window. The frame carries no candidates,
    so SSE consumers that do not know the field ignore it.
    """
    frame = "data: " + json.dumps({"cowcatStatus": message}) + "\n\n"
    try:
        sys.stdout.write(frame)
        sys.stdout.flush()
    except (BrokenPipeError, OSError):
        pass


def cmd_stream(args):
    """Stream Gemini SSE through stdout while the router owns quota/gate/ledger.

    Swift never needs the API key: it launches this command and parses the SSE
    `data:` lines. Reservations are settled from the stream's usageMetadata.
    """
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; cloud models are blocked (use an on-device model)",
             model=getattr(args, "model", None))
    reg = load_registry_strict()
    model = args.model.replace("models/", "")
    entry = None
    for m in (reg.get("gemini") or {}).get("models") or []:
        if isinstance(m, dict) and (m.get("name") or "").replace("models/", "") == model:
            entry = m
            break
    if entry is None:
        if model.startswith("open:"):
            fail(EXIT_POLICY, "wrong_verb",
                 "model '%s' is an open-net model; stream only runs gemini models"
                 % model, model=model)
        if model.startswith("cloud:") or model.startswith("local:"):
            fail(EXIT_POLICY, "session_managed_model",
                 "model '%s' is session-managed; router.py stream cannot execute it. "
                 "Use a LmStudio session, then record usage with log --session/--tokens"
                 % model, model=model)
        fail(EXIT_POLICY, "unknown_model",
             "model '%s' is not in the registry (gemini)" % model, model=model)
    fam = entry.get("family") or family_of(model)
    klass = model_class("gemini", entry)
    tier = entry.get("tier", "free")
    ws = args.workspace or workspace_label()

    if getattr(args, "body_file", None):
        try:
            with open(args.body_file, "r", encoding="utf-8") as f:
                body = json.load(f)
        except (OSError, ValueError) as e:
            fail(EXIT_FAIL, "body_file", str(e))
        if not isinstance(body, dict):
            fail(EXIT_FAIL, "body_file", "body JSON must be an object")
    else:
        prompt = args.prompt
        if args.prompt_file:
            prompt = _read_text_file(args.prompt_file, "prompt_file")
        if not prompt:
            fail(EXIT_FAIL, "prompt", "Provide --prompt or --prompt-file.")
        body = {"contents": [{"parts": [{"text": prompt}]}]}
        if args.system:
            body["systemInstruction"] = {"parts": [{"text": args.system}]}
    apply_gemini_generation_limits(body, model, args.max_output_tokens,
                                   args.thinking_budget)
    if mobile_mode(args):
        _apply_mobile_gemini(body)

    estimated_input = max(1, len(json.dumps(body)) // 4)

    gate_state = load_state()
    load_reservations()
    load_idem()
    bad = [os.path.basename(p) for p in CORRUPT_PATHS
           if os.path.basename(p) in ("usage.json", "reservations.json",
                                      "idempotency.json")]
    if bad and not args.allow_corrupt_reset:
        fail(EXIT_POLICY, "state_corrupt",
             "quota state was corrupt and has been quarantined; refusing admission",
             files=sorted(set(bad)))
    ok, code, detail = gate_check(reg, model, fam, args.approval_topic, gate_state,
                                  tier=tier, caller_ws=ws,
                                  allow_self_approval=args.allow_self_approval)
    if not ok:
        fail(code, "gate", detail, model=model)
    key = load_api_key()
    if not key:
        fail(EXIT_FAIL, "api_key", "No Gemini API key (GEMINI_API_KEY env or config.json).")

    lim = effective_limits(reg, fam)
    # Admission before reservation (see cmd_call): quota first for its message,
    # then configured bounds, both read-only, then the duplicate-loop guard.
    pre_ok, pre_reason, pre_retry = check_quota(
        load_state(), fam, lim, input_tokens=estimated_input, klass=klass)
    if not pre_ok and (pre_retry <= 0 or not args.wait):
        fail(EXIT_QUOTA, "quota", pre_reason, family=fam)
    enforce_bounds(fam, estimated_input, klass=klass)
    enforce_loop_guard(fam, request_fingerprint(fam, model, body))
    rid = None
    retry_s = 0
    for _ in range(5):
        with state_lock():
            st = load_state()
            rf = load_reservations()
            reconcile_stale_reservations(rf)
            okq, reason, retry_s = check_quota(st, fam, lim,
                                               input_tokens=estimated_input,
                                               klass=klass)
            if okq:
                fe = today_family(st, fam)
                ts = now_iso()
                fe["requests"] += 1
                fe.setdefault("call_times", []).append(ts)
                fe.setdefault("token_times", []).append({"ts": ts, "n": estimated_input})
                prune_call_times(fe)
                rid = "r%s%s" % (rf.get("next", 1), secrets.token_hex(2))
                rf["next"] = rf.get("next", 1) + 1
                rf["items"][rid] = {"id": rid, "family": fam, "model": model,
                                    "ws": ws, "day": pacific_today(), "started": ts,
                                    "status": "pending", "attempts": 0,
                                    "tier": tier, "token_ts": ts,
                                    "estimated_input_tokens": estimated_input}
                save_json(STATE_PATH, st)
                save_reservations(rf)
                break
        if retry_s <= 0 or not args.wait:
            fail(EXIT_QUOTA, "quota", reason, family=fam)
        wait_s = min(retry_s, 65.0)
        _stream_status("%s - waiting %ds for the Gemini quota window"
                       % (reason, max(1, int(round(wait_s)))))
        time.sleep(wait_s)
    if rid is None:
        fail(EXIT_QUOTA, "quota",
             "still over per-minute limit after retries", family=fam)

    _install_termination_handler()
    url = "%s/%s:streamGenerateContent?alt=sse" % (
        API_BASE, urllib.parse.quote(model))
    attempt = 0
    while True:
        req = urllib.request.Request(
            url, data=json.dumps(body).encode("utf-8"),
            headers={"Content-Type": "application/json", "x-goog-api-key": key})
        t0 = time.time()
        usage = {}
        actual_model = model
        finish = None
        text_len = 0
        got_data = False
        relayed = False  # any SSE byte already written to stdout this attempt
        try:
            with _http_open(req, args.timeout) as resp:
                while True:
                    raw = resp.readline()
                    if not raw:
                        break
                    line = raw.decode("utf-8", errors="replace")
                    sys.stdout.write(line)
                    sys.stdout.flush()
                    stripped = line.strip()
                    if not stripped.startswith("data:"):
                        continue
                    payload = stripped[5:].strip()
                    if not payload or payload == "[DONE]":
                        continue
                    try:
                        obj = json.loads(payload)
                    except ValueError:
                        continue
                    # Only a relayed JSON data frame (real output) makes a
                    # retry unsafe; comments and empty keepalives do not.
                    relayed = True
                    if obj.get("error"):
                        settle_failed(rid, "stream error")
                        fail(EXIT_FAIL, "stream_error",
                             json.dumps(obj.get("error"))[:800], reservation=rid)
                    if obj.get("usageMetadata"):
                        usage = obj["usageMetadata"]
                    if obj.get("modelVersion"):
                        actual_model = obj["modelVersion"]
                    for cand in obj.get("candidates") or []:
                        finish = cand.get("finishReason") or finish
                        for part in (cand.get("content", {}) or {}).get("parts") or []:
                            if isinstance(part, dict) and "text" in part:
                                text_len += len(part["text"])
                        got_data = True
            break
        except urllib.error.HTTPError as e:
            # The failure happened before any SSE bytes were relayed, so a
            # transient provider 429/5xx can be retried on the same slot
            # without duplicating output. A per-minute 429 retries; a daily
            # quota 429 is definite and fails immediately (see _classify_http).
            err_body = e.read().decode("utf-8", errors="replace")[:800]
            retry_after = _retry_after_seconds(e.headers.get("Retry-After"),
                                               err_body)
            if _classify_http(e.code, err_body, retry_after) == "transient" \
                    and not relayed \
                    and attempt < getattr(args, "retries", 2):
                attempt += 1
                _bump_attempts(rid)
                time.sleep(_backoff_delay(attempt, retry_after,
                                          getattr(args, "max_backoff", 30.0)))
                continue
            settle_failed(rid, "HTTP %d" % e.code)
            fail(EXIT_FAIL, "http_%d" % e.code, err_body, reservation=rid)
        except TimeoutError:
            settle_unknown(rid, "stream timeout: delivery uncertain")
            fail(EXIT_FAIL, "timeout",
                 "stream timed out after partial output; reservation kept as unknown",
                 reservation=rid)
        except urllib.error.URLError as e:
            reason_txt = str(getattr(e, "reason", e))
            low = reason_txt.lower()
            pre_delivery = any(k in low for k in
                               ("refused", "name or service", "nodename", "getaddrinfo"))
            if pre_delivery and not got_data:
                settle_failed(rid, "connection failed pre-delivery")
            else:
                settle_unknown(rid, "stream connection error: delivery uncertain")
            fail(EXIT_FAIL, "network", reason_txt, reservation=rid)
        except Exception as e:  # noqa: BLE001 - ambiguous transport failure
            settle_unknown(rid, "stream exception: delivery uncertain")
            fail(EXIT_FAIL, "stream_exception", str(e), reservation=rid)
        except KeyboardInterrupt:
            settle_unknown(rid, "interrupted mid-stream")
            raise

    if not got_data:
        settle_unknown(rid, "empty stream")
        fail(EXIT_FAIL, "empty_stream",
             "stream ended without any candidate text", reservation=rid)
    in_tok = int(usage.get("promptTokenCount") or estimated_input)
    out_tok = int(usage.get("candidatesTokenCount") or max(1, text_len // 4))
    duration = round(time.time() - t0, 2)
    actual_family = family_of(actual_model)
    if actual_family not in (reg.get("quota_limits") or {}) \
            or actual_family == "gemini-other":
        actual_family = fam
    price_model = actual_model if actual_family != fam else model
    cost_actual, cost_notional = compute_cost(reg, "gemini", price_model,
                                              actual_family, in_tok, out_tok)
    settle_success(rid, in_tok, out_tok, cost_actual, cost_notional,
                   duration, actual_model, actual_family=actual_family,
                   actual_model=actual_model)
    return 0


BIONIC_PROJECTS_DIR = os.environ.get("BIONIC_PROJECTS_DIR") or os.path.join(
    os.path.expanduser("~"), ".lmstudio", "apps", "bionic", "projects")
SESSION_USAGE_PATH = os.path.join(STATE_DIR, "session_usage.json")


def _find_lmstudio_project(spec):
    if os.path.isdir(spec):
        return spec
    try:
        names = os.listdir(BIONIC_PROJECTS_DIR)
    except OSError:
        return None
    low = spec.lower()
    for name in names:
        path = os.path.join(BIONIC_PROJECTS_DIR, name)
        if name.lower().startswith(low):
            return path
        try:
            with open(os.path.join(path, "project.json")) as f:
                if (json.load(f).get("name") or "").lower() == low:
                    return path
        except (OSError, ValueError):
            pass
    return None


def _lmstudio_session_estimate(project_spec, session_spec):
    project_dir = _find_lmstudio_project(project_spec)
    if not project_dir:
        raise ValueError("project not found: %s" % project_spec)
    db = os.path.join(project_dir, ".internal", "ng-sessions.sqlite")
    if not os.path.exists(db):
        raise ValueError("session database not found for %s" % project_spec)
    import sqlite3
    conn = sqlite3.connect("file:%s?mode=ro" % db, uri=True, timeout=5)
    try:
        row = conn.execute(
            "select session_id, session_name, committed_head_entry_id "
            "from sessions where session_id like ? order by updated_timestamp desc limit 1",
            (session_spec + "%",)).fetchone()
        if not row:
            raise ValueError("session not found: %s" % session_spec)
        session_id, session_name, head = row
        in_chars = out_chars = 0
        seen = set()
        while head and head not in seen:
            seen.add(head)
            entry = conn.execute(
                "select previous_id, entry_json from chat_entries where id=?",
                (head,)).fetchone()
            if not entry:
                break
            prev, raw = entry
            try:
                obj = json.loads(raw)
            except ValueError:
                obj = {}
            msg = obj.get("message") or {}
            role = msg.get("role")
            text = "".join(part.get("text", "")
                           for part in msg.get("parts", [])
                           if part.get("type") == "text")
            if role == "assistant":
                out_chars += len(text)
            elif role in ("user", "system", "tool"):
                in_chars += len(text)
            head = prev
        return {
            "project": os.path.basename(project_dir),
            "session": session_id,
            "session_name": session_name or "",
            "input_tokens": max(0, (in_chars + 3) // 4),
            "output_tokens": max(0, (out_chars + 3) // 4),
            "input_chars": in_chars,
            "output_chars": out_chars,
        }
    finally:
        conn.close()


def _session_delta(project, session, in_now, out_now):
    with state_lock():
        d = load_json(SESSION_USAGE_PATH, {"version": 1, "sessions": {}})
        key = project + "/" + session
        last = d["sessions"].get(key) or {"in": 0, "out": 0}
        din = max(0, in_now - int(last.get("in", 0)))
        dout = max(0, out_now - int(last.get("out", 0)))
        d["sessions"][key] = {"in": in_now, "out": out_now, "updated": now_iso()}
        save_json(SESSION_USAGE_PATH, d)
        return din, dout


LMSTUDIO_DEFAULT_BASE = "http://127.0.0.1:1234/v1"


def _registry_model(reg, selector):
    bare = (selector or "").replace("models/", "")
    for provider in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap", "copilot"):
        for m in (reg.get(provider) or {}).get("models", []):
            # Check selectability per model: `m` is the current model here, not a
            # stale leftover from the previous provider (which made open-net
            # silently un-routable whenever the last non-open-net model lacked a
            # key). Open-net models without a key stay hidden.
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            ident = (m.get("name") or m.get("id") or "").replace("models/", "")
            api_model = (m.get("api_model") or "").replace("models/", "")
            if ident == bare or (m.get("id") or "") == selector \
                    or (api_model and api_model == bare):
                return provider, m
    return None, None


_LMS_REACH_CACHE = {"at": 0.0, "ok": None}


def _lmstudio_reachable(timeout=1.2):
    """Is the LM Studio server answering? Cached briefly per process so one
    dispatch run costs at most one probe."""
    now = time.time()
    if (_LMS_REACH_CACHE["ok"] is not None
            and now - _LMS_REACH_CACHE["at"] < 5):
        return _LMS_REACH_CACHE["ok"]
    try:
        req = urllib.request.Request(_lmstudio_base() + "/models")
        with _http_open(req, timeout) as resp:
            ok = 200 <= resp.status < 300
    except Exception:  # noqa: BLE001 - offline is the expected miss
        ok = False
    _LMS_REACH_CACHE.update(at=now, ok=ok)
    return ok


_LMSTUDIO_PROBE = {"at": 0.0, "base": None}


def _lmstudio_port():
    """The port LM Studio is actually serving on.

    The default 1234 is only a default: another app can already hold it, in
    which case LM Studio starts on 1235 and every hard-coded 1234 dial fails as
    'connection refused' — which looked like dead LAN peers when the peers were
    healthy and loaded. Ask `lms server status`, then confirm by probing.
    """
    try:
        lms = _lms_path(os.environ)
        out = subprocess.run([lms, "server", "status"], capture_output=True,
                             text=True, timeout=8)
        blob = (out.stdout or "") + (out.stderr or "")
        m = re.search(r"running on port\s+(\d+)", blob, re.IGNORECASE)
        if m:
            return int(m.group(1))
    except Exception:  # noqa: BLE001 - detection is best effort
        pass
    return None


def _lmstudio_base():
    env = os.environ.get("LMSTUDIO_BASE_URL")
    if env:
        return env.rstrip("/")
    cfg = load_json(os.path.join(SKILL_DIR, "config.json"), {})
    if cfg.get("lmstudio_base_url"):
        return str(cfg["lmstudio_base_url"]).rstrip("/")
    now = time.time()
    cached = _LMSTUDIO_PROBE
    if cached["base"] and now - cached["at"] < 60:
        return cached["base"]
    port = _lmstudio_port()
    candidates = ([port] if port else []) + [1234, 1235, 1236]
    for candidate in candidates:
        base = "http://127.0.0.1:%d/v1" % candidate
        try:
            with _http_open(base + "/models", 0.6) as r:
                if r.status == 200:
                    _LMSTUDIO_PROBE.update(at=now, base=base)
                    return base
        except Exception:  # noqa: BLE001 - try the next candidate
            continue
    return (port and "http://127.0.0.1:%d/v1" % port) or LMSTUDIO_DEFAULT_BASE


_WAKE_CACHE = {"at": 0.0, "status": None}
_WAKE_FALSE_VALUES = ("0", "false", "off", "no")


def open_net_enabled(environment=None):
    """Open-network providers (HuggingFace, OpenRouter, NVIDIA, Groq, ...) are
    hidden behind an explicit opt-in: the app passes COWCAT_AI_ENABLE_OPEN_NET=1
    only when the user enables "Open-network models" in Settings, and they must
    be enabled regardless of whether a key is required. The standalone CLI keeps
    open-net visible when the variable is absent, so nothing here changes for
    direct router runs."""
    env = os.environ if environment is None else environment
    return env.get("COWCAT_AI_ENABLE_OPEN_NET") in (None, "", "1")


def open_net_selectable(reg, model):
    """An open-net registry model is visible/routable only when the caller has
    explicitly enabled open-network models AND the endpoint's API key is present.
    A model that needs a key stays hidden until the key exists."""
    if not open_net_enabled():
        return False
    ep_id = (model.get("endpoint") or "").strip()
    ep = next((e for e in ((reg.get("open_networks") or {}).get("endpoints") or [])
               if e.get("id") == ep_id), {})
    return bool(_open_net_key(ep))


def wake_local_enabled(environment=None):
    """The app's "Wake local models" switch. Unset means enabled."""
    env = os.environ if environment is None else environment
    value = env.get("COWCAT_AI_WAKE_LOCAL_MODELS")
    if value is None:
        return True
    return value.strip().lower() not in _WAKE_FALSE_VALUES


def _lms_path(environment=None):
    env = os.environ if environment is None else environment
    explicit = (env.get("LMS_BIN") or "").strip()
    home = env.get("HOME") or os.path.expanduser("~")
    candidates = []
    if explicit:
        candidates.append(explicit)
    candidates += [os.path.join(home, ".lmstudio/bin/lms"),
                   "/opt/homebrew/bin/lms",
                   "/usr/local/bin/lms"]
    for directory in (env.get("PATH") or "").split(os.pathsep):
        if directory:
            candidates.append(os.path.join(directory, "lms"))
    for path in candidates:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


def _probe_local_models():
    """GET /v1/models and count ids (JIT lists every downloaded model)."""
    try:
        req = urllib.request.Request(_lmstudio_base() + "/models")
        with _http_open(req, 2) as resp:
            data = json.loads(resp.read().decode("utf-8", errors="replace"))
    except Exception:  # noqa: BLE001 - a count is optional detail
        return None
    rows = data.get("data") if isinstance(data, dict) else None
    if not isinstance(rows, list):
        return None
    return sum(1 for row in rows if isinstance(row, dict) and row.get("id"))


def wake_local(environment=None, start_timeout=25):
    """Make sure the LM Studio server answers before dispatch, so local and
    LM Link models are visible to a JIT-loading server. Never raises.

    With JIT on, GET /v1/models lists every downloaded model and inference
    loads the chosen one on the right device. No model is loaded here."""
    env = os.environ if environment is None else environment
    if not wake_local_enabled(env):
        return {"status": "disabled"}
    now = time.time()
    if _WAKE_CACHE["status"] is not None and now - _WAKE_CACHE["at"] < 10:
        return _WAKE_CACHE["status"]
    if _lmstudio_reachable():
        status = {"status": "ready", "models": _probe_local_models()}
    else:
        lms = _lms_path(env)
        if not lms:
            status = {"status": "unavailable", "reason": "lms not found"}
        else:
            run_env = dict(os.environ)
            run_env.update(environment or {})
            try:
                subprocess.run([lms, "server", "start"],
                               capture_output=True, text=True,
                               timeout=start_timeout, env=run_env)
            except Exception as e:  # noqa: BLE001 - wake is best-effort
                status = {"status": "unavailable",
                          "reason": "server start failed: %s" % e}
            else:
                _LMS_REACH_CACHE.update(at=0.0, ok=None)
                ready = False
                for _ in range(3):
                    if _lmstudio_reachable():
                        ready = True
                        break
                    time.sleep(0.5)
                status = ({"status": "ready", "models": _probe_local_models()}
                          if ready else
                          {"status": "unavailable",
                           "reason": "server did not answer after start"})
    _WAKE_CACHE.update(at=time.time(), status=status)
    return status


def _reasoning_text(value):
    """Flatten a provider reasoning field (string or typed-part list).

    OpenAI-compatible servers expose thinking as `reasoning_content` (LM
    Studio, llama.cpp, vLLM) or `reasoning` (some hosted providers)."""
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        parts = []
        for part in value:
            if isinstance(part, dict):
                text = part.get("text")
                if not isinstance(text, str):
                    text = part.get("summary")
                if not isinstance(text, str):
                    text = part.get("reasoning")
                if isinstance(text, str):
                    parts.append(text)
            elif isinstance(part, str):
                parts.append(part)
        return "".join(parts)
    return ""


def finish_is_truncated(reason):
    """True when a finish/stop reason means the output ceiling was hit."""
    return str(reason or "").strip().lower() in _TRUNCATED_FINISH_REASONS


def _usage_tokens(usage):
    """(input, output) tokens across OpenAI and Gemini-style usage shapes."""
    usage = usage if isinstance(usage, dict) else {}
    tin = usage.get("prompt_tokens")
    if tin is None:
        tin = usage.get("input_tokens")
    tout = usage.get("completion_tokens")
    if tout is None:
        tout = usage.get("output_tokens")
    try:
        return int(tin or 0), int(tout or 0)
    except (TypeError, ValueError):
        return 0, 0


def _normalize_tool_calls(calls):
    """Canonical OpenAI tool_calls: string arguments and a stable id.

    Some providers return `function.arguments` as an object or omit the id;
    both break the app and queue when the call is replayed."""
    if not isinstance(calls, list):
        return None
    out = []
    for call in calls:
        if not isinstance(call, dict):
            continue
        fn = call.get("function") if isinstance(call.get("function"), dict) else {}
        name = fn.get("name") or call.get("name")
        if not name:
            continue
        args = fn.get("arguments")
        if not isinstance(args, str):
            args = json.dumps(args if args is not None else {})
        digest = hashlib.sha256((str(name) + ":" + args).encode("utf-8")).hexdigest()[:16]
        out.append({
            "id": call.get("id") or ("call_" + digest),
            "type": call.get("type") or "function",
            "function": {"name": name, "arguments": args},
        })
    return out or None


def _openai_message(data):
    """Extract (content, reasoning, finish_reason, tool_calls) from an
    OpenAI-style body.

    Content may be a string or a list of typed parts depending on provider."""
    try:
        choice = data["choices"][0]
    except (KeyError, IndexError, TypeError):
        return "", "", None, None
    message = choice.get("message") or {}
    content = message.get("content")
    if isinstance(content, list):
        content = "".join(part.get("text", "") for part in content
                          if isinstance(part, dict))
    reasoning = message.get("reasoning_content")
    if reasoning is None:
        reasoning = message.get("reasoning")
    if reasoning is None:
        reasoning = message.get("reasoning_details")
    tool_calls = _normalize_tool_calls(message.get("tool_calls"))
    if tool_calls is None:
        # Legacy function_call shape (older OpenAI-compatible servers).
        legacy = message.get("function_call")
        if isinstance(legacy, dict) and legacy.get("name"):
            tool_calls = _normalize_tool_calls([
                {"type": "function", "function": legacy}])
    return (content or "", _reasoning_text(reasoning),
            choice.get("finish_reason"), tool_calls)


def _messages_have_image(messages):
    for msg in messages or []:
        if not isinstance(msg, dict):
            continue
        content = msg.get("content")
        if isinstance(content, list):
            for part in content:
                if isinstance(part, dict) and str(part.get("type") or "").lower() \
                        .startswith("image"):
                    return True
    return False


_REJECTION_HINTS = (
    "not supported", "unsupported", "does not support", "not allowed",
    "not available", "unknown parameter", "unrecognized", "invalid",
    "not enabled", "only supported", "cannot be used",
)


def _learn_capability_from_error(model, detail, tools_sent=False,
                                 json_sent=False, image_sent=False):
    """Turn a provider 400 naming a rejected capability into a measurement.

    Providers word these differently; only a rejection that both looks like a
    parameter rejection and names the capability is recorded. The observation
    expires (see learned_capability) and a later success overrides it."""
    low = str(detail or "").lower()
    if not any(hint in low for hint in _REJECTION_HINTS):
        return
    if tools_sent and ("tool" in low or "function" in low):
        record_capability_observation(model, "tools", False, detail)
    if json_sent and ("response_format" in low or "json" in low):
        record_capability_observation(model, "json", False, detail)
    if image_sent and ("image" in low or "vision" in low or "image_url" in low):
        record_capability_observation(model, "vision", False, detail)


def _copilot_chat_body(body):
    """Copilot chat/completions: GPT/reasoning ids need max_completion_tokens."""
    model = str(body.get("model") or "")
    if _copilot_uses_max_completion_tokens(model) and "max_tokens" in body:
        if "max_completion_tokens" not in body:
            body["max_completion_tokens"] = body["max_tokens"]
        body.pop("max_tokens", None)
    # llama.cpp/client-only extension Copilot rejects with a bare 400.
    body.pop("chat_template_kwargs", None)
    return body


def _content_text(content):
    """Flatten OpenAI content (string or typed parts) to plain text."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(
            part if isinstance(part, str) else str(part.get("text") or "")
            for part in content
            if isinstance(part, str) or isinstance(part, dict))
    return "" if content is None else str(content)


def _copilot_responses_content(content, role):
    """Translate chat content parts to Responses input content parts.

    Chat uses `text`/`image_url`; Responses uses `input_text`/`input_image`
    with a plain URL string. Assistant turns are flattened to text because
    Responses input images are user-only."""
    if not isinstance(content, list):
        return "" if content is None else content
    parts, texts = [], []
    for part in content:
        if isinstance(part, str):
            texts.append(part)
            continue
        if not isinstance(part, dict):
            continue
        typ = str(part.get("type") or "").lower()
        if typ in ("text", "input_text", "output_text"):
            text = part.get("text")
            if isinstance(text, str):
                if role == "user":
                    parts.append({"type": "input_text", "text": text})
                else:
                    texts.append(text)
        elif typ in ("image_url", "input_image") and role == "user":
            image = part.get("image_url")
            detail = None
            if isinstance(image, dict):
                detail = image.get("detail")
                url = image.get("url")
            else:
                url = image
            if isinstance(url, str) and url:
                item = {"type": "input_image", "image_url": url}
                if isinstance(detail, str) and detail:
                    item["detail"] = detail
                parts.append(item)
    if role == "user" and parts:
        return parts
    return "".join(texts)


def _copilot_responses_body(body):
    """Translate an OpenAI-chat body into Copilot's Responses API shape."""
    out = {"model": body.get("model"), "stream": False, "store": False}
    instructions = []
    input_items = []
    for msg in body.get("messages") or []:
        if not isinstance(msg, dict):
            continue
        role = msg.get("role")
        content = msg.get("content")
        if role in ("system", "developer"):
            text = _content_text(content)
            if text:
                instructions.append(text)
            continue
        if role == "assistant":
            calls = msg.get("tool_calls") or []
            text = _content_text(content)
            if isinstance(calls, list) and calls:
                if text and not text.startswith("[tool] "):
                    input_items.append({"role": "assistant", "content": text})
                for call in calls:
                    if not isinstance(call, dict):
                        continue
                    fn = call.get("function") if isinstance(call.get("function"), dict) else {}
                    args = fn.get("arguments")
                    if not isinstance(args, str):
                        args = json.dumps(args if args is not None else {})
                    input_items.append({
                        "type": "function_call",
                        "call_id": call.get("id") or "",
                        "name": fn.get("name") or "",
                        "arguments": args,
                    })
            else:
                input_items.append({"role": "assistant", "content": text})
            continue
        if role == "tool":
            text = _content_text(content) if not isinstance(content, (dict, list)) \
                else json.dumps(content)
            input_items.append({"type": "function_call_output",
                                "call_id": msg.get("tool_call_id") or "",
                                "output": text})
            continue
        input_items.append({
            "role": "user",
            "content": _copilot_responses_content(content, "user"),
        })
    out["input"] = input_items
    if instructions:
        out["instructions"] = "\n\n".join(instructions)
    if body.get("max_tokens") is not None:
        out["max_output_tokens"] = body["max_tokens"]
    elif body.get("max_completion_tokens") is not None:
        out["max_output_tokens"] = body["max_completion_tokens"]
    elif body.get("max_output_tokens") is not None:
        out["max_output_tokens"] = body["max_output_tokens"]
    tools = body.get("tools")
    if isinstance(tools, list) and tools:
        converted = []
        for spec in tools:
            if not isinstance(spec, dict):
                continue
            fn = spec.get("function") if isinstance(spec.get("function"), dict) else None
            if fn and fn.get("name"):
                item = {"type": "function", "name": fn["name"]}
                if fn.get("description"):
                    item["description"] = fn["description"]
                if fn.get("parameters") is not None:
                    item["parameters"] = fn["parameters"]
                converted.append(item)
            elif spec.get("type") == "function" and spec.get("name"):
                converted.append(spec)
        if converted:
            out["tools"] = converted
            if body.get("tool_choice"):
                out["tool_choice"] = body["tool_choice"]
    response_format = body.get("response_format")
    if isinstance(response_format, dict):
        kind = str(response_format.get("type") or "").lower()
        if kind == "json_schema":
            schema = response_format.get("json_schema") \
                if isinstance(response_format.get("json_schema"), dict) else {}
            fmt = {"type": "json_schema"}
            if schema.get("name"):
                fmt["name"] = schema["name"]
            if schema.get("schema") is not None:
                fmt["schema"] = schema["schema"]
            if schema.get("strict") is not None:
                fmt["strict"] = bool(schema["strict"])
            if schema.get("description"):
                fmt["description"] = schema["description"]
            out["text"] = {"format": fmt}
        elif kind == "json_object":
            out["text"] = {"format": {"type": "json_object"}}
    return out


def _copilot_responses_message(data):
    """(content, reasoning, finish_reason, tool_calls) from a Responses body."""
    if not isinstance(data, dict):
        return "", "", None, None
    texts, reasoning_parts, calls = [], [], []
    for item in data.get("output") or []:
        if not isinstance(item, dict):
            continue
        itype = item.get("type")
        if itype == "function_call" and item.get("name"):
            args = item.get("arguments")
            if not isinstance(args, str):
                args = json.dumps(args if args is not None else {})
            calls.append({"id": item.get("call_id") or item.get("id"),
                          "type": "function",
                          "function": {"name": item["name"],
                                       "arguments": args}})
        elif itype == "message":
            for part in item.get("content") or []:
                if isinstance(part, dict) and part.get("type") == "output_text" \
                        and isinstance(part.get("text"), str):
                    texts.append(part["text"])
        elif itype == "reasoning":
            for part in item.get("summary") or []:
                if isinstance(part, dict) and isinstance(part.get("text"), str):
                    reasoning_parts.append(part["text"])
    status = str(data.get("status") or "").lower()
    details = data.get("incomplete_details") \
        if isinstance(data.get("incomplete_details"), dict) else {}
    finish = "stop"
    if status == "incomplete":
        reason = str(details.get("reason") or "").lower()
        finish = ("length" if reason in ("max_output_tokens", "")
                  else "content_filter")
    return ("".join(texts), "".join(reasoning_parts), finish,
            _normalize_tool_calls(calls))


def _copilot_error_from_responses(data):
    """Error message from a Responses body, or None."""
    if not isinstance(data, dict):
        return None
    err = data.get("error")
    if isinstance(err, dict) and err.get("message"):
        return str(err["message"])[:800]
    if isinstance(err, str) and err:
        return err[:800]
    details = data.get("incomplete_details")
    if str(data.get("status") or "").lower() == "incomplete" \
            and isinstance(details, dict):
        reason = str(details.get("reason") or "").lower()
        if reason and reason != "max_output_tokens":
            return "response incomplete (%s)" % reason
    return None


def apply_thinking_control(body, thinking_budget):
    """Map a thinking budget onto an OpenAI-compatible request body.

    These servers expose thinking through the chat template: a budget <= 0 asks
    the template to skip the reasoning phase. Before this, `--thinking-budget`
    was accepted by `openai-call` and silently ignored, so a coder model could
    spend the whole output budget thinking and return an empty reply."""
    if thinking_budget is None:
        return body
    if thinking_budget <= 0:
        body.setdefault("chat_template_kwargs", {})["enable_thinking"] = False
    return body


_CREDITS_MARKERS = (
    "exceeds your available credits", "insufficient credit", "insufficient credits",
    "credit balance is too low", "out of credits", "add credits",
    "exceeds your balance", "weight_exceeds_budget", "insufficient_quota",
)


def _credits_error(code, detail):
    """True when a provider refused a call for lack of credits/balance.

    HTTP 402 is the standard payment-required signal (OpenRouter answers it
    with `weight_exceeds_budget`); some providers report credit exhaustion as
    a 429 `insufficient_quota`. Anything else is an ordinary HTTP error."""
    if code == 402:
        return True
    low = (detail or "").lower()
    return any(marker in low for marker in _CREDITS_MARKERS)


def _last_user_text(body):
    """Text of the last user message: the task the credits fallback must fit."""
    for msg in reversed(body.get("messages") or []):
        if not isinstance(msg, dict) or msg.get("role") != "user":
            continue
        content = msg.get("content")
        if isinstance(content, str):
            return content
        if isinstance(content, list):
            return " ".join(str(part.get("text") or "")
                            for part in content
                            if isinstance(part, dict) and part.get("text"))
    return ""


def _credits_fallback(reg, requested_model, prompt_text=""):
    """Best free/local model that can run an openai-call for this request.

    Returned with the credits error so a caller (the app's chat, a CLI user)
    can retry the same turn on a model that costs nothing. Only
    openai-call-able providers are considered (This Mac, LAN, free
    open-network) so the id can be passed straight back to `openai-call`.
    Returns a registry model id or None when nothing is available."""
    task_class = classify_task((prompt_text or "")[:2000])
    rt = load_runtime()
    banned = blacklist_models(rt)
    sensitive = sensitive_mode()
    primary = _primary_model_ident()
    class_rank = {"strong": 0, "standard": 1, "lite": 2}
    live_local = _live_local_models(reg)
    excluded = excluded_devices(reg)
    load_map = queue_load_by_model()
    best = None
    for prov in ("lmstudio-local", "llamaswap", "open-net"):
        for m in (reg.get(prov) or {}).get("models", []) or []:
            if not isinstance(m, dict):
                continue
            ident = m.get("id") or m.get("name")
            if not ident or ident == requested_model:
                continue
            if prov == "open-net":
                if (m.get("kind") or "chat") != "chat":
                    continue
                if m.get("tier") not in (None, "", "free"):
                    continue
                if not open_net_selectable(reg, m):
                    continue
            if prov == "lmstudio-local" and (
                    model_excluded(m, excluded)
                    or not _local_model_live(m, live_local)):
                continue
            if prov == "llamaswap" and not llamaswap_selectable(reg, m):
                continue
            if prov == "llamaswap" and _is_primary_llamaswap_server(
                    prov, m, primary):
                continue
            # Sensitive mode applies to every provider, open-net included: a
            # hosted free model is still WAN egress.
            if sensitive and not _privacy_allows(prov, "trusted-LAN", m):
                continue
            if canonical_model(ident) in banned or blacklist_refusal(ident):
                continue
            if circuit_open(ident):
                continue
            strengths = set(m.get("strengths") or [])
            fit = task_class in strengths or m.get("specialty") == task_class
            load_now = load_map.get(canonical_model(ident), 0)
            saturated = load_now >= int(m.get("max_concurrency") or 1)
            rank = (0 if fit else 1,
                    0 if prov in ("lmstudio-local", "llamaswap") else 1,
                    1 if saturated else 0,
                    class_rank.get(m.get("capability_class", "standard"), 1),
                    ident)
            if best is None or rank < best[0]:
                best = (rank, ident)
    return best[1] if best else None


def cmd_openai_call(args):
    explicit_budget, _ = explicit_thinking_budget(args)
    args.thinking_budget = explicit_budget
    reg = load_registry_strict()
    # The llamaswap overlay is what `list` and `dispatch` see; without merging it
    # here, the router could route to a llama-swap model this command then calls
    # unknown. One registry view for both decisions.
    reg = registry_with_llamaswap(reg)
    provider, entry = _registry_model(reg, args.model)
    provider = (entry or {}).get("provider") or provider
    if not entry or provider not in ("lmstudio-cloud", "lmstudio-local",
                                     "open-net", "llamaswap", "copilot"):
        fail(EXIT_POLICY, "unknown_model",
             "openai-call requires a registry cloud, local, open-net, llama-swap, "
             "or Copilot model", model=args.model)
    if sensitive_mode():
        detail = sensitive_refusal(provider, entry, args.model)
        if detail:
            fail(EXIT_POLICY, "privacy_domain", detail, model=args.model)
    if (entry.get("kind") or "chat") != "chat":
        fail(EXIT_POLICY, "wrong_kind",
             "model '%s' is kind '%s'; use 'embed' for embedding models"
             % (args.model, entry.get("kind")), model=args.model)
    if provider in ("lmstudio-cloud", "lmstudio-local"):
        wake_local()  # the OpenAI adapter needs the server up; JIT loads
    fam = entry.get("family") or provider
    # LAN/local models get a much longer default than hosted providers; an
    # explicit --timeout still wins.
    args.timeout = resolve_model_timeout(getattr(args, "timeout", None),
                                         args.model, provider, fam)
    api_model = entry.get("api_model") or args.model.split(":", 1)[-1]
    # Paid gate for every provider. `billing_active` and approval polls are
    # Gemini-tier controls (they describe the Gemini free/paid split), so they
    # are not applied to LM Studio Cloud credits or open-network billing; the
    # shared paid toggle is the gate those providers answer to.
    if entry.get("tier") in ("paid", "gated") and not paid_enabled():
        fail(EXIT_POLICY, "paid_disabled",
             "paid models are disabled (shared toggle defaults off; enable from "
             "the Router Dashboard or: router.py paid enable)", model=args.model)
    klass = model_class(provider, entry,
                        _llamaswap_server_by_id(entry.get("server"))
                        if provider == "llamaswap" else None)
    enforce_bounds(fam, klass=klass)
    if provider == "lmstudio-local":
        live = _live_local_models(reg)
        if not _local_model_live(entry, live):
            detail = ("no local chat model is loaded in LM Studio on This Mac; "
                      "load a model or pick another one"
                      if live == set() else
                      "model '%s' belongs to an LM Link peer that is not connected; "
                      "reconnect the device or pick a model this Mac can serve"
                      % api_model)
            fail(EXIT_POLICY, "device_disconnected", detail,
                 model=args.model, api_model=api_model)
    prompt = ""
    if args.body_file:
        try:
            with open(args.body_file, encoding="utf-8") as f:
                body = json.load(f)
        except (OSError, ValueError) as e:
            fail(EXIT_FAIL, "body_file", str(e))
    else:
        prompt = args.prompt
        if args.prompt_file:
            prompt = _read_text_file(args.prompt_file, "prompt_file")
        if not prompt:
            fail(EXIT_FAIL, "prompt", "Provide --prompt, --prompt-file, or --body-file")
        body = {"messages": [{"role": "user", "content": prompt}]}
    body["model"] = api_model
    body["stream"] = False
    if args.body_file:
        effective_budget = explicit_budget
    else:
        effective_budget, _ = resolve_thinking_budget(
            explicit_budget, classify_task(prompt[:2000]))
    args.thinking_budget = effective_budget
    if effective_budget is not None:
        # chat_template_kwargs is a llama.cpp / LM Studio extension. Generic
        # WAN providers reject unknown body fields with 400, so never send it
        # unless the provider's adapter actually understands it (this also
        # applies when a queued code job forwards its default 0 budget).
        if thinking_kwargs_supported(provider):
            apply_thinking_control(body, effective_budget)
    # A body-file or queued job may carry the llama.cpp-only field; strip it for
    # every adapter that does not understand it so strict WAN providers never
    # answer a known-bad field with 400.
    if not thinking_kwargs_supported(provider):
        body.pop("chat_template_kwargs", None)
    # llama.cpp's server (behind llama-swap) reuses the KV cache for an
    # unchanged prompt prefix when cache_prompt is true. Multi-round agent
    # chats re-send the same 50-70k-token prefix every round; without the
    # hint a full prefill is recomputed each time. Only llama-swap gets the
    # field: generic WAN providers reject unknown body keys with 400 and LM
    # Studio manages prefix caching itself.
    if provider == "llamaswap":
        body["cache_prompt"] = True
    else:
        body.pop("cache_prompt", None)
    # An explicit CLI or body-file token cap is a caller budget: the
    # empty-reply retry below must not silently widen it. Check every OpenAI
    # cap key because some providers require max_completion_tokens.
    _cap_keys = ("max_tokens", "max_completion_tokens", "max_output_tokens")
    cap_locked = args.max_output_tokens is not None or any(
        key in body for key in _cap_keys)
    if args.max_output_tokens is not None:
        body["max_tokens"] = args.max_output_tokens
    if mobile_mode(args):
        # Mobile mode's terse default cap applies to hosted providers only.
        # A LAN/LM Link model must never be silently truncated by the phone
        # transport; an explicit --max-output-tokens still sets a budget.
        if not is_local_or_lan_provider(provider, entry) \
                and not any(key in body for key in _cap_keys):
            body["max_tokens"] = MOBILE_OUTPUT_TOKENS
            cap_locked = True
        msgs = body.setdefault("messages", [])
        if msgs and msgs[0].get("role") == "system":
            msgs[0]["content"] = (str(msgs[0].get("content") or "") + "\n\n"
                                  + MOBILE_INSTRUCTION)
        else:
            msgs.insert(0, {"role": "system", "content": MOBILE_INSTRUCTION})
    tools_sent = bool(body.get("tools"))
    json_sent = body.get("response_format") is not None
    image_sent = _messages_have_image(body.get("messages"))
    url_candidates = []
    cap_key = "max_tokens"
    is_copilot_responses = False
    if provider == "open-net":
        endpoint = next((e for e in open_net_endpoints(reg)
                         if e.get("id") == entry.get("endpoint")), None)
        if endpoint is None:
            fail(EXIT_POLICY, "unknown_endpoint",
                 "open-net model '%s' has no matching endpoint" % args.model,
                 model=args.model)
        if not _open_net_key(endpoint):
            fail(EXIT_POLICY, "api_key",
                 "open network '%s' needs a key: set %s or config.json "
                 "open_net_keys.%s" % (endpoint["id"],
                                        endpoint.get("key_env") or "<env var>",
                                        endpoint["id"]), model=args.model)
        if not _open_net_allowed(endpoint["base_url"]):
            fail(EXIT_POLICY, "insecure_url",
                 "open network '%s' must use https (http only for loopback)"
                 % endpoint["id"], model=args.model)
        if endpoint.get("id") == "openrouter" \
                and ("tools" in body or "tool_choice" in body):
            # OpenRouter may route to any provider that accepts the request;
            # without require_parameters it can pick one that ignores `tools`
            # and answer as a plain chat model. Keep caller prefs intact.
            provider_prefs = body.get("provider")
            if not isinstance(provider_prefs, dict):
                provider_prefs = {}
                body["provider"] = provider_prefs
            provider_prefs.setdefault("require_parameters", True)
        if _open_net_tokens_field(endpoint) == "max_completion_tokens":
            # Even with no cap set yet, the truncation retry must write the
            # field this endpoint accepts (Groq/Cerebras reject max_tokens).
            cap_key = "max_completion_tokens"
            if "max_tokens" in body:
                if "max_completion_tokens" not in body:
                    body["max_completion_tokens"] = body["max_tokens"]
                body.pop("max_tokens", None)
        url = endpoint["base_url"].rstrip("/") + "/chat/completions"
        headers = {"Content-Type": "application/json"}
        headers.update(_open_net_headers(endpoint))
    elif provider == "llamaswap":
        server = _llamaswap_server_by_id(entry.get("server"))
        if not server:
            fail(EXIT_POLICY, "unknown_server",
                 "llama-swap model '%s' has no configured server" % args.model,
                 model=args.model)
        key = _llamaswap_key(server)
        if not key:
            fail(EXIT_POLICY, "api_key",
                 "no key for llama-swap server '%s': set %s or llamaswap_keys.%s"
                 % (server.get("id"), server.get("key_env") or "<env var>",
                    server.get("id")), model=args.model)
        headers = {"Content-Type": "application/json",
                   "Authorization": "Bearer " + key}
        bases = _llamaswap_ordered_urls(server)
        if not bases:
            fail(EXIT_FAIL, "unreachable",
                 "no URL configured for llama-swap server '%s'" % server.get("id"))
        # JIT box: the model may be unloaded, and the path may drop mid-call.
        # Walk the candidates until one answers, prewarming on each.
        failing = []
        original_bases = list(bases)
        retried = False
        while bases:
            pick = bases[0]
            try:
                if llamaswap_auto():
                    if _llamaswap_status_map(pick, key).get(api_model) != "loaded":
                        llamaswap_prewarm(server, api_model, key=key, url=pick)
                _llamaswap_mark_good(server, pick)
                break
            except Exception as e:  # noqa: BLE001 - try the other path
                failing.append("%s (%s)" % (pick, e))
                bases.pop(0)
                if not bases:
                    # A JIT box is briefly unreachable while the model loads or
                    # the service restarts; one short retry beats a spurious
                    # "unreachable" on the user's first call.
                    if not retried:
                        retried = True
                        time.sleep(2)
                        bases = list(original_bases)
                        continue
                    fail(EXIT_FAIL, "unreachable",
                         "llama-swap server '%s' unreachable on every path: %s"
                         % (server.get("id"), "; ".join(failing)))
        url_candidates = [b + "/v1/chat/completions" for b in bases]
        url = url_candidates.pop(0) if url_candidates else (bases[0] + "/v1/chat/completions")
    elif provider == "copilot":
        token = _copilot_token()
        if not token:
            fail(EXIT_POLICY, "api_key",
                 "GitHub Copilot needs a gh login or GH_TOKEN/GITHUB_TOKEN",
                 model=args.model)
        base = _copilot_base_url()
        if not _open_net_allowed(base):
            fail(EXIT_POLICY, "insecure_url",
                 "Copilot base URL must use https (http only for loopback)",
                 model=args.model)
        headers = _copilot_headers(token)
        if (entry.get("transport") or "chat") == "responses":
            # Responses-only Copilot models reject /chat/completions.
            body = _copilot_responses_body(body)
            is_copilot_responses = True
            cap_key = "max_output_tokens"
            url = base + "/responses"
        else:
            body = _copilot_chat_body(body)
            cap_key = ("max_completion_tokens"
                       if _copilot_uses_max_completion_tokens(api_model)
                       else "max_tokens")
            url = base + "/chat/completions"
    else:
        url = _lmstudio_base() + "/chat/completions"
        headers = {"Content-Type": "application/json"}
        key = os.environ.get("LMSTUDIO_API_KEY")
        if key:
            headers["Authorization"] = "Bearer " + key
    # A body-file may supply a cap under a different OpenAI key; point the
    # truncation retry at the key actually present in the outgoing body.
    if cap_key not in body:
        for _key in ("max_completion_tokens", "max_output_tokens"):
            if _key in body:
                cap_key = _key
                break
    enforce_loop_guard(fam, request_fingerprint(fam, api_model, body),
                       klass=klass)
    t0 = time.time()
    in_tok = out_tok = 0
    reply, reasoning, finish, tool_calls, usage = "", "", None, None, {}
    # A reasoning model can spend the whole budget thinking and emit no content.
    # Re-sending the same cap cannot help, so widen it (bounded) before failing.
    for _attempt in range(3):
        req = urllib.request.Request(
            url, data=json.dumps(body).encode("utf-8"), headers=headers)
        try:
            # Never follow a redirect: every provider request carries a key
            # (open-network bearer, llama-swap server key, or none for local),
            # and urllib would replay the Authorization header to the target.
            response = _NO_REDIRECT_OPENER.open(req, timeout=args.timeout)
            with response as resp:
                data = json.loads(resp.read().decode("utf-8"))
            if is_copilot_responses:
                err = _copilot_error_from_responses(data)
                if err:
                    fail(EXIT_FAIL, "provider_error", err)
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", errors="replace")[:1200]
            low = detail.lower()
            # A rejection naming a capability teaches the router which quirks
            # this model has, so later dispatch/gateway calls avoid the same
            # request instead of repeating the 400 forever.
            if e.code in (400, 422):
                _learn_capability_from_error(args.model, detail, tools_sent,
                                             json_sent, image_sent)
            # llama-swap says exactly what went wrong when a prompt is too big;
            # pass that through as its own kind so callers can pick a wider
            # model instead of parsing a provider blob.
            if ("exceed_context" in low or "context size" in low
                    or "context length" in low or "n_ctx" in low and "token" in low):
                fail(EXIT_FAIL, "context_exceeded", detail)
            # Credits exhaustion is not a generic outage: name it, and name a
            # free/local model the caller can retry the same turn on.
            if _credits_error(e.code, detail):
                fallback = _credits_fallback(reg, args.model,
                                             _last_user_text(body))
                fail(EXIT_BILLING, "credits",
                     "provider credits exhausted (HTTP %d): %s"
                     % (e.code, detail[:500]),
                     model=args.model, fallback=fallback)
            fail(EXIT_FAIL, "http_%d" % e.code, detail)
        except Exception as e:  # noqa: BLE001
            # The JIT box may have left the network between selection and the
            # request: try the other path before declaring failure.
            if provider == "llamaswap" and url_candidates:
                WARNINGS.append("llama-swap '%s' dropped on %s; retrying on %s"
                                % (server.get("id"), url, url_candidates[0]))
                url = url_candidates.pop(0)
                continue
            fail(EXIT_FAIL, "network", str(e))
        if provider == "llamaswap":
            _llamaswap_mark_good(server, url.rsplit("/v1/chat/completions", 1)[0])
        # The provider accepted the request with these extras; record them as
        # measured capability facts (no-op when unchanged).
        if tools_sent:
            record_capability_observation(args.model, "tools", True,
                                          "request with tools succeeded")
        if json_sent:
            record_capability_observation(args.model, "json", True,
                                          "request with response_format succeeded")
        if image_sent:
            record_capability_observation(args.model, "vision", True,
                                          "request with image input succeeded")
        usage = data.get("usage") or {}
        _tin, _tout = _usage_tokens(usage)
        in_tok += _tin
        out_tok += _tout
        if is_copilot_responses:
            reply, reasoning, finish, tool_calls = _copilot_responses_message(data)
        else:
            reply, reasoning, finish, tool_calls = _openai_message(data)
        if reply.strip() or tool_calls:
            break
        cap = int(body.get(cap_key) or 0)
        bumped = min(max(cap * 2, 512), 8192)
        # Never widen a caller-specified or mobile-default budget.
        if not finish_is_truncated(finish) or bumped <= cap or cap_locked:
            break
        body[cap_key] = bumped
    # Empty content is not success: an issuing model cannot distinguish a silent
    # provider from a real answer. Fail retryably so the queue rotates models.
    if not reply.strip() and not tool_calls:
        kind = "truncated" if finish_is_truncated(finish) else "empty_reply"
        fail(EXIT_FAIL, kind,
             "provider returned no message content"
             + (" (stopped at max_output_tokens during reasoning)"
                if finish_is_truncated(finish) else ""),
             finish_reason=finish,
             usage={"prompt_tokens": in_tok, "completion_tokens": out_tok})
    duration = round(time.time() - t0, 2)
    cost_actual, cost_notional = compute_cost(reg, provider, args.model, fam,
                                              in_tok, out_tok)
    ws = args.workspace or workspace_label()
    with state_lock():
        state = load_state()
        record_call(state, fam, in_tok, out_tok, duration_s=duration,
                    cost_actual=cost_actual, cost_notional=cost_notional,
                    ws=ws, klass=klass)
        save_json(STATE_PATH, state)
    truncated = finish_is_truncated(finish)
    warnings = (["reply truncated at max_output_tokens (finish_reason=%s)"
                % (finish or "length")] if truncated else [])
    # llama-swap happily accepts a prompt larger than its advertised window and
    # reports truncated=false either way, so state the mismatch instead of
    # letting a silently mangled answer look healthy.
    try:
        ctx_limit = int(entry.get("context") or 0)
        prompt_tokens = int(in_tok or 0)
        if ctx_limit and prompt_tokens > ctx_limit:
            warnings.append(
                "prompt used %d tokens against a %d-token context window; the "
                "provider may have dropped content silently"
                % (prompt_tokens, ctx_limit))
    except (TypeError, ValueError):
        pass
    if args.json:
        print(json.dumps({"model": data.get("model") or api_model,
                          "family": fam, "provider": provider, "reply": reply,
                          "reasoning": reasoning,
                          "thinking_budget": args.thinking_budget,
                          "finish_reason": finish,
                          "tool_calls": tool_calls or [],
                          "truncated": truncated, "warnings": warnings,
                          "usage": usage, "duration_s": duration,
                          "tokens_in": _usage_tokens(usage)[0] or None,
                          "tokens_out": _usage_tokens(usage)[1] or None,
                          "paid": entry.get("tier") in ("paid", "gated"),
                          "cost_usd": cost_actual,
                          "notional_usd": cost_notional}, indent=2))
    else:
        print(reply)
        for warning in warnings:
            print("warning: " + warning, file=sys.stderr)
    return 0


def _open_net_endpoint_for(reg, ep_id):
    return next((e for e in open_net_endpoints(reg) if e.get("id") == ep_id), None)


def _select_embedding_model(reg):
    """Best embedding model by metadata: free/unknown price, then larger context."""
    cands = []
    for m in (reg.get("open-net") or {}).get("models", []):
        if (m.get("kind") or "chat") != "embedding" or not open_net_selectable(reg, m):
            continue
        ep = _open_net_endpoint_for(reg, m.get("endpoint"))
        if not ep:
            continue
        pin = (m.get("pricing") or {}).get("in_per_mtok")
        free = 0.0 if not pin else float(pin)
        cands.append((free, -(m.get("context") or 0), m.get("id") or "", m, ep))
    if not cands:
        fail(EXIT_FAIL, "no_embedding_model",
             "no selectable embedding model (enable open-network models and run probe-open-net --update-registry)")
    cands.sort(key=lambda c: (c[0], c[1], c[2]))
    return cands[0][3], cands[0][4]


def cmd_embed(args):
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; network embedding models are blocked")
    reg = load_registry_strict()
    if getattr(args, "model", None):
        provider, entry = _registry_model(reg, args.model)
        if not entry:
            fail(EXIT_POLICY, "unknown_model", "unknown model %s" % args.model,
                 model=args.model)
        if (entry.get("kind") or "chat") != "embedding":
            fail(EXIT_POLICY, "wrong_kind",
                 "model %s is kind '%s', not an embedding model"
                 % (args.model, entry.get("kind") or "chat"), model=args.model)
        ep = _open_net_endpoint_for(reg, entry.get("endpoint"))
    else:
        entry, ep = _select_embedding_model(reg)
    if not ep:
        fail(EXIT_POLICY, "unknown_endpoint", "embedding model has no endpoint")
    key = _open_net_key(ep)
    if not key:
        fail(EXIT_POLICY, "api_key", "no key for open network '%s'" % ep.get("id"))
    if not _open_net_allowed(ep["base_url"]):
        fail(EXIT_POLICY, "insecure_url", "endpoint must use https (http only for loopback)")
    if getattr(args, "input_file", None):
        raw = _read_text_file(args.input_file, "input_file")
        try:
            parsed = json.loads(raw)
        except ValueError:
            parsed = [ln for ln in raw.splitlines() if ln.strip()]
        if isinstance(parsed, str):
            inputs = [parsed]
        elif isinstance(parsed, list) and all(isinstance(x, str) for x in parsed):
            inputs = parsed
        else:
            fail(EXIT_FAIL, "bad_input",
                 "input_file must be a string, a JSON string array, or newline-separated lines")
    else:
        inputs = [args.input] if getattr(args, "input", None) else None
    if not inputs:
        fail(EXIT_FAIL, "input", "Provide --input or --input-file")
    api_model = entry.get("api_model") or entry.get("id")
    # Embeddings had no paid check at all; the shared toggle is the gate for
    # open-network billing (Gemini's billing_active does not describe it).
    if entry.get("tier") in ("paid", "gated") and not paid_enabled():
        fail(EXIT_POLICY, "paid_disabled",
             "paid embedding models are disabled (enable the shared paid toggle)",
             model=getattr(args, "model", None))
    body = {"model": api_model,
            "input": inputs[0] if len(inputs) == 1 else inputs,
            "encoding_format": "float"}
    url = ep["base_url"].rstrip("/") + "/embeddings"
    headers = _open_net_headers(ep)
    headers["Content-Type"] = "application/json"
    t0 = time.time()
    try:
        req = urllib.request.Request(url, data=json.dumps(body).encode("utf-8"),
                                     headers=headers)
        with _NO_REDIRECT_OPENER.open(req, timeout=args.timeout) as resp:
            data = json.loads(resp.read().decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:600]
        if e.code in (401, 403):
            fail(EXIT_POLICY, "auth", "auth failed (HTTP %d): %s" % (e.code, detail),
                 model=getattr(args, "model", None))
        if e.code == 404:
            fail(EXIT_POLICY, "unsupported",
                 "endpoint has no /embeddings or rejects the model: %s" % detail,
                 model=getattr(args, "model", None))
        fail(EXIT_FAIL, "http_%d" % e.code, detail)
    except Exception as e:  # noqa: BLE001
        fail(EXIT_FAIL, "network", str(e))
    rows = data.get("data") if isinstance(data, dict) else None
    if not isinstance(rows, list) or not rows or not isinstance(rows[0], dict) \
            or not isinstance(rows[0].get("embedding"), list):
        fail(EXIT_FAIL, "bad_response",
             "embeddings response has no data[].embedding",
             model=getattr(args, "model", None))
    vectors = [r.get("embedding") for r in rows]
    duration = round(time.time() - t0, 3)
    usage = (data.get("usage") or {}) if isinstance(data, dict) else {}
    in_tok = int(usage.get("prompt_tokens") or usage.get("total_tokens") or 0)
    ws = getattr(args, "workspace", None) or workspace_label()
    pin = (entry.get("pricing") or {}).get("in_per_mtok")
    try:
        notional = round(in_tok * float(pin) / 1e6, 6) if pin else 0.0
    except (TypeError, ValueError):
        notional = 0.0
    with state_lock():
        state = load_state()
        record_call(state, "open-net", in_tok, 0, duration_s=duration,
                    cost_actual=0.0, cost_notional=notional, ws=ws)
        save_json(STATE_PATH, state)
    dims = len(vectors[0]) if vectors and isinstance(vectors[0], list) else 0
    if getattr(args, "json", False):
        print(json.dumps({"model": api_model, "provider": "open-net",
                          "kind": "embedding", "count": len(vectors),
                          "dims": dims, "duration_s": duration,
                          "embeddings": vectors}, indent=2))
    else:
        print("%s: %d vector(s), dim %d, %.2fs"
              % (api_model, len(vectors), dims, duration))
    return 0


def cmd_log(args):
    if getattr(args, "tokens_only", False):
        fam = args.family or "lmstudio-local"
        if args.tokens_in < 0 or args.tokens_out < 0:
            fail(EXIT_FAIL, "usage", "token counts must be >= 0")
        # Tokens-only is the post-lease half of a session-managed turn: the
        # request was already booked by `authorize`, so this must add tokens
        # without adding a request. It still has to classify the model and
        # stamp the token window — otherwise per-class token totals (and the
        # bounded daily/TPM windows that read them) would miss every
        # session-managed call.
        try:
            klass = resolve_model_class(load_registry_strict(),
                                        args.model or "", fam)
        except Exception:  # noqa: BLE001 - accounting must not fail the log
            klass = getattr(args, "klass", None)
        with state_lock():
            st = load_state()
            fe = today_family(st, fam)
            ws = args.workspace or workspace_label()
            apply_usage(fe, args.tokens_in, args.tokens_out, None, None, None,
                        ws, ws_requests=0, klass=klass)
            ts = now_iso()
            if args.tokens_in:
                fe.setdefault("token_times", []).append(
                    {"ts": ts, "n": int(args.tokens_in)})
                if klass:
                    cb = fe.setdefault("by_class", {}).setdefault(
                        klass, {"requests": 0, "in": 0, "out": 0,
                                "cost_usd": 0.0})
                    cb.setdefault("token_times", []).append(
                        {"ts": ts, "n": int(args.tokens_in)})
            prune_call_times(fe)
            save_json(STATE_PATH, st)
        if args.json:
            print(json.dumps({"ok": True, "family": fam,
                              "tokens_in": args.tokens_in,
                              "tokens_out": args.tokens_out,
                              "requests": 0}))
        else:
            print("logged %d+%d tokens to %s (no request increment)"
                  % (args.tokens_in, args.tokens_out, fam))
        return 0
    reqs = args.requests if args.requests is not None else 1
    if reqs < 1:
        fail(EXIT_FAIL, "usage", "--requests must be >= 1")
    if args.tokens_in < 0 or args.tokens_out < 0:
        fail(EXIT_FAIL, "usage", "token counts must be >= 0")
    reg = load_registry_strict()
    model = args.model or ""
    provider = None
    fam = None
    session_info = None
    if getattr(args, "session", None):
        raw = args.session
        if "/" in raw:
            project_spec, session_spec = raw.rsplit("/", 1)
        else:
            project_spec, session_spec = "", raw
            for name in os.listdir(BIONIC_PROJECTS_DIR) \
                    if os.path.isdir(BIONIC_PROJECTS_DIR) else []:
                try:
                    _lmstudio_session_estimate(os.path.join(BIONIC_PROJECTS_DIR, name),
                                             session_spec)
                    project_spec = os.path.join(BIONIC_PROJECTS_DIR, name)
                    break
                except ValueError:
                    continue
        if not project_spec:
            fail(EXIT_POLICY, "session", "session not found: %s" % raw)
        try:
            session_info = _lmstudio_session_estimate(project_spec, session_spec)
        except ValueError as e:
            fail(EXIT_POLICY, "session", str(e))
        din, dout = _session_delta(session_info["project"], session_info["session"],
                                   session_info["input_tokens"],
                                   session_info["output_tokens"])
        if not model:
            model = "session:%s" % session_info["session"][:8]
        fam = args.family or "lmstudio-cloud"
        provider = fam
        if args.tokens_in == 0 and args.tokens_out == 0:
            args.tokens_in, args.tokens_out = din, dout
            session_info["delta_tokens_in"] = din
            session_info["delta_tokens_out"] = dout
            session_info["estimated"] = True
    if args.family:
        fam = args.family
        if fam in ("lmstudio-cloud", "lmstudio-local", "open-net", "copilot"):
            provider = fam
        elif fam.startswith("gemini") or fam == "gemma4-api":
            provider = "gemini"
        else:
            fail(EXIT_POLICY, "unknown_family",
                 "unknown family '%s'; use lmstudio-cloud, lmstudio-local, "
                 "copilot, gemini-*, or gemma4-api" % fam)
    elif model.startswith("cloud:"):
        fam, provider = "lmstudio-cloud", "lmstudio-cloud"
    elif model.startswith("local:"):
        fam, provider = "lmstudio-local", "lmstudio-local"
    elif model.startswith("open:"):
        fam, provider = "open-net", "open-net"
    elif model.startswith("copilot:"):
        fam, provider = "copilot", "copilot"
    else:
        found = None
        bare = model.replace("models/", "")
        for pkey in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap", "copilot"):
            for m in (reg.get(pkey) or {}).get("models", []):
                ident = m.get("name") or m.get("id") or ""
                if ident.replace("models/", "") == bare:
                    found = (pkey, m.get("family") or family_of(ident))
                    break
            if found:
                break
        if not found:
            fail(EXIT_POLICY, "unknown_model",
                 "model '%s' is not in the registry; prefix cloud:/local: or pass "
                 "--family" % model)
        provider, fam = found
    if provider == "open-net" and not open_net_enabled():
        fail(EXIT_POLICY, "open_net_disabled",
             "open-network models are disabled; enable them in cowcat.ai Settings "
             "(or set COWCAT_AI_ENABLE_OPEN_NET=1)")
    cost_actual, cost_notional = compute_cost(reg, provider, model, fam,
                                              args.tokens_in, args.tokens_out)
    ws = args.workspace or workspace_label()
    try:
        klass = resolve_model_class(reg, model or "", fam)
    except Exception:  # noqa: BLE001 - accounting must not fail the log
        klass = None
    with state_lock():
        state = load_state()
        record_call(state, fam, args.tokens_in, args.tokens_out,
                    duration_s=args.duration_s, cost_actual=cost_actual,
                    cost_notional=cost_notional, ws=ws, requests=reqs,
                    klass=klass)
        save_json(STATE_PATH, state)
    if args.json:
        payload = {"family": fam, "provider": provider,
                   "requests": reqs, "tokens_in": args.tokens_in,
                   "tokens_out": args.tokens_out,
                   "cost_usd": cost_actual,
                   "notional_usd": cost_notional,
                   "workspace": ws}
        if session_info:
            payload["session"] = session_info
        print(json.dumps(payload, indent=2))
    else:
        print("logged %d request(s), +%d in / +%d out tokens to family '%s' (cost=%s)"
              % (reqs, args.tokens_in, args.tokens_out, fam,
                 "unknown" if cost_actual is None else "$%.4f" % cost_actual))
    return 0


def cmd_cost(args):
    state = load_state()
    reg = load_registry_strict()
    days = sorted(state.get("days", {}).keys())
    if args.days:
        days = days[-args.days:]
    agg = {}
    for d in days:
        for fam, u in state["days"][d].get("families", {}).items():
            a = agg.setdefault(fam, {"requests": 0, "in": 0, "out": 0, "cost": 0.0,
                                     "notional": 0.0, "unpriced": 0, "cache_hits": 0})
            a["requests"] += u.get("requests", 0)
            a["in"] += u.get("input_tokens", 0)
            a["out"] += u.get("output_tokens", 0)
            a["cost"] += u.get("cost_usd", 0.0)
            a["notional"] += u.get("notional_usd", 0.0)
            a["unpriced"] += u.get("unpriced", 0)
            a["cache_hits"] += u.get("cache_hits", 0)
    tot_c = round(sum(a["cost"] for a in agg.values()), 6)
    tot_n = round(sum(a["notional"] for a in agg.values()), 6)
    if args.json:
        print(json.dumps({"schema": 1, "days": days,
                          "billing_active": bool(reg.get("billing_active")),
                          "totals": {"actual_usd": tot_c, "notional_usd": tot_n},
                          "families": agg}, indent=2))
        return 0
    print("Cost report — last %d active day(s): %s" % (len(days), ", ".join(days) or "none"))
    for fam in sorted(agg):
        a = agg[fam]
        extra = ""
        if a["unpriced"]:
            extra += "  [%d unpriced, notional incomplete]" % a["unpriced"]
        if a["cache_hits"]:
            extra += "  [%d cache hits]" % a["cache_hits"]
        print("  %-20s req=%-5d tok(in/out)=%d/%d  actual=$%.4f  notional=$%.4f%s"
              % (fam, a["requests"], a["in"], a["out"], a["cost"], a["notional"], extra))
    print("  TOTAL actual=$%.4f  notional=$%.4f" % (tot_c, tot_n))
    if not reg.get("billing_active"):
        print("  note: billing_active=false → Gemini actual=$0 (free tier); LM Studio cloud"
              " credits are always real spend; notional compares paid rates.")
    return 0


def cmd_optimize(args):
    reg = load_registry_strict()
    state = load_state()
    rf = load_reservations()
    day = state.get("days", {}).get(pacific_today(), {"families": {}, "decisions": []})
    fams = day.get("families", {})
    tips = []
    for fam, lim in sorted((reg.get("quota_limits") or {}).items()):
        if fam.startswith("_") or not isinstance(lim, dict):
            continue
        eff = effective_limits(reg, fam)
        rpd = eff.get("rpd")
        used = fams.get(fam, {}).get("requests", 0)
        lat = fams.get(fam, {}).get("lat") or {}
        avg_lat = (lat["sum"] / lat["n"]) if lat.get("n") else None
        if rpd:
            pct = 100 * used // rpd
            if used >= rpd:
                tips.append("EXHAUSTED: '%s' hit %d/%d rpd — route to fallback family"
                            " until midnight PT" % (fam, used, rpd))
            elif pct >= 80:
                tips.append("HIGH UTILIZATION: '%s' at %d%% (%d/%d) — shift bulk work"
                            % (fam, pct, used, rpd))
        if avg_lat and avg_lat > 30:
            tips.append("SLOW: '%s' averaging %.0fs — reserve for non-latency-sensitive tasks"
                        % (fam, avg_lat))
    hits = sum(f.get("cache_hits", 0) for f in fams.values())
    if hits:
        tips.append("cache: %d hit(s) today — $0 and zero quota consumed" % hits)
    pend = [i for i in rf.get("items", {}).values() if i.get("status") == "pending"]
    unk = [i for i in rf.get("items", {}).values() if i.get("status") == "unknown"]
    if pend:
        tips.append("reservations: %d pending (in flight)" % len(pend))
    if unk:
        tips.append("reservations: %d unknown outcomes — quota may be slightly"
                    " conservative; run 'compact' to reconcile" % len(unk))
    dlog = load_json(DISPATCH_LOG_PATH, [])[-50:]
    if dlog:
        picks = {}
        for r in dlog:
            m = (r.get("primary") or {}).get("model", "?")
            picks[m] = picks.get(m, 0) + 1
        top = max(picks.items(), key=lambda kv: kv[1])
        tips.append("dispatch history: %d decisions; most-picked '%s' (%dx)"
                    % (len(dlog), top[0], top[1]))
    for model in sorted(circuit_snapshot()):
        tips.append("CIRCUIT OPEN: %s excluded until cooldown expires" % model)
    if not tips:
        tips.append("all healthy: no exhausted families, no slow averages, low utilization")
    if args.json:
        print(json.dumps({"schema": 1, "date": pacific_today(),
                          "recommendations": tips}, indent=2))
        return 0
    print("Optimization report — %s (Pacific)" % pacific_today())
    print("Recommendations:")
    for t in tips:
        print("  - %s" % t)
    return 0


# ---------- capability routing helpers ----------

TASK_KEYWORDS = {
    "vision": ("image", "photo", "screenshot", "diagram", "visual", "ocr"),
    "code": ("code", "function", "class ", "debug", "bug", "swift", "python",
             "javascript", "typescript", "rust", "sql", "api", "compile", "test"),
    "extraction": ("extract", "json", "schema", "parse", "structured", "fields"),
    "summarization": ("summarize", "summary", "tl;dr", "condense", "shorten"),
    "research": ("research", "compare", "analyze", "source", "cite", "evidence",
                 "investigate", "literature"),
}


def classify_task(text):
    low = (text or "").lower()
    scores = {name: sum(1 for word in words if word in low)
              for name, words in TASK_KEYWORDS.items()}
    best = max(scores, key=lambda k: scores[k])
    return best if scores[best] > 0 else "chat"


# Master dispatcher rule: code dispatches default to no thinking. A coder or
# reasoning model that spends its output budget thinking can return an empty or
# truncated reply and makes every review job many times slower. Callers
# override per dispatch: thinking_budget > 0 allows reasoning, 0 forces it off
# for any task class.
CODE_THINKING_BUDGET = 0
THINKING_BUDGET_MAX = 100_000


def peek_text(path, limit=2000):
    """First `limit` characters of a text file, or "" when unreadable."""
    if not path:
        return ""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return ""


def classification_text(dispatch_task="", prompt="", prompt_file=None):
    """Text used to decide task class (and thinking default) for a dispatch."""
    parts = [str(dispatch_task or "")]
    if prompt:
        parts.append(str(prompt)[:2000])
    if prompt_file:
        parts.append(peek_text(prompt_file))
    return "\n".join(p for p in parts if p)


def explicit_thinking_budget(args):
    """(budget, is_explicit) from CLI args; --no-thinking means budget 0."""
    budget = getattr(args, "thinking_budget", None)
    if getattr(args, "no_thinking", False) and budget is None:
        return 0, True
    if budget is None:
        return None, False
    return max(-1, min(THINKING_BUDGET_MAX, int(budget))), True


def resolve_thinking_budget(explicit, task_class):
    """Per-dispatch thinking budget: explicit wins; code defaults to 0."""
    if explicit is not None:
        return max(-1, min(THINKING_BUDGET_MAX, int(explicit))), True
    if task_class == "code":
        return CODE_THINKING_BUDGET, False
    return None, False


def gemini_allows_zero_thinking(model):
    """Gemini flash-lite and Gemma reject thinkingBudget 0 with HTTP 400."""
    low = str(model or "").lower()
    return not ("flash-lite" in low or "gemma" in low)


def thinking_kwargs_supported(provider):
    """Providers whose OpenAI-compatible server understands chat_template_kwargs.

    llama-swap (llama.cpp) and LM Studio local/cloud map enable_thinking to the
    chat template. Generic open-network endpoints and Copilot reject unknown
    body fields with 400, so they never receive chat_template_kwargs."""
    return provider in _THINKING_KWARGS_PROVIDERS


def quality_stats(entries, task_class=None):
    scoped = [e for e in entries
              if task_class and e.get("task_class") == task_class]
    if scoped:
        entries = scoped
    ratings = [e.get("quality") for e in entries if isinstance(e.get("quality"), int)]
    outcomes = [e.get("success") for e in entries if e.get("success") is not None]
    n = max(len(ratings), len(outcomes))
    # Shrink sparse samples toward neutral priors: quality 3.0, success 0.5.
    avg_quality = (sum(ratings) + 6.0) / (len(ratings) + 2.0)
    success_rate = (sum(1 for x in outcomes if x) + 1.0) / (len(outcomes) + 2.0)
    return {"n": n, "avg_quality": round(avg_quality, 3),
            "success_rate": round(success_rate, 3),
            "ratings": len(ratings), "outcomes": len(outcomes),
            "scoped": bool(scoped), "task_class": task_class}


FITNESS_HALF_LIFE_DAYS = 7.0


def fitness_load():
    d = load_json(FITNESS_PATH, {"version": 1, "models": {}})
    if not isinstance(d, dict) or not isinstance(d.get("models"), dict):
        d = {"version": 1, "models": {}}
    return d


def fitness_record(model, task_class, ok, latency_s=None, empty=False,
                   truncated=False, retries=0, cost_usd=None):
    """Record one observed outcome. The queue is the sensor: these samples are
    what the selector actually learns from, not human opinion."""
    model = canonical_model(model)
    task_class = task_class or "chat"
    with state_lock():
        d = fitness_load()
        entry = d["models"].setdefault(model, {"classes": {}, "events": []})
        entry["events"].append({
            "ts": now_iso(), "task_class": task_class, "ok": bool(ok),
            "latency_s": None if latency_s is None else round(float(latency_s), 2),
            "empty": bool(empty), "truncated": bool(truncated),
            "retries": int(retries or 0),
            "cost_usd": cost_usd})
        # Raw events drive decayed stats; keep the tail bounded.
        entry["events"] = entry["events"][-400:]
        agg = entry["classes"].setdefault(task_class, {})
        agg["n"] = int(agg.get("n", 0)) + 1
        agg["ok"] = int(agg.get("ok", 0)) + (1 if ok else 0)
        agg["empty"] = int(agg.get("empty", 0)) + (1 if empty else 0)
        agg["truncated"] = int(agg.get("truncated", 0)) + (1 if truncated else 0)
        agg["retries"] = int(agg.get("retries", 0)) + int(retries or 0)
        if latency_s is not None:
            lat = agg.setdefault("latencies", [])
            lat.append(round(float(latency_s), 2))
            agg["latencies"] = lat[-50:]
        d["models"][model] = entry
        save_json(FITNESS_PATH, d)


def _decay_weight(ts_text):
    try:
        age = (datetime.now(PACIFIC) - datetime.fromisoformat(ts_text)).total_seconds()
    except (TypeError, ValueError):
        return 0.0
    if age < 0:
        return 1.0
    return 0.5 ** (age / (FITNESS_HALF_LIFE_DAYS * 86400.0))


def fitness_stats(model, task_class=None, min_weight=0.05):
    """Decayed outcome statistics for one model, optionally one task class.

    Recent samples dominate: a model that was good last month but truncates
    today must lose to the one that works today. Sparse data shrinks toward
    neutral priors so an unknown model is not punished for being new."""
    model = canonical_model(model)
    entry = fitness_load()["models"].get(model) or {}
    return _fitness_stats_entry(model, entry, task_class, min_weight=min_weight)


def _fitness_stats_entry(model, entry, task_class=None, min_weight=0.05):
    """Decayed stats from one already-loaded fitness entry (no file read)."""
    model = canonical_model(model)
    entry = entry if isinstance(entry, dict) else {}
    events = [e for e in (entry.get("events") or [])
              if isinstance(e, dict)
              and (not task_class or e.get("task_class") == task_class)]
    weight = 0.0
    ok_w = 0.0
    empty_w = 0.0
    trunc_w = 0.0
    retry_w = 0.0
    latencies = []
    for event in events:
        w = _decay_weight(event.get("ts"))
        if w < min_weight:
            continue
        weight += w
        if event.get("ok"):
            ok_w += w
        if event.get("empty"):
            empty_w += w
        if event.get("truncated"):
            trunc_w += w
        retry_w += w * float(event.get("retries") or 0)
        if event.get("latency_s") is not None:
            latencies.append((float(event["latency_s"]), w))
    # shrink to priors: success 0.5, plus two pseudo-observations
    success = (ok_w + 1.0) / (weight + 2.0)
    empty_rate = empty_w / weight if weight else 0.0
    truncation_rate = trunc_w / weight if weight else 0.0
    retries_per_job = retry_w / weight if weight else 0.0
    p50 = p95 = None
    if latencies:
        ordered = sorted(latencies)
        total = sum(w for _, w in ordered)
        def at(fraction):
            target = total * fraction
            seen = 0.0
            for value, w in ordered:
                seen += w
                if seen >= target:
                    return value
            return ordered[-1][0]
        p50, p95 = at(0.5), at(0.95)
    return {"n": len(events), "weight": round(weight, 2),
            "success": round(success, 3),
            "empty_rate": round(empty_rate, 3),
            "truncation_rate": round(truncation_rate, 3),
            "retries_per_job": round(retries_per_job, 2),
            "p50_latency": p50, "p95_latency": p95,
            "task_class": task_class, "model": model}


def job_task_class(job):
    """Task class for a job, derived from its recorded class or its text —
    the queue records outcomes against the kind of work that produced them."""
    stored = job.get("task_class")
    if stored in ("chat", "code", "vision", "extraction", "summarization",
                  "research"):
        return stored
    text = classification_text(
        dispatch_task=job.get("dispatch_task") or "",
        prompt_file=job.get("prompt_file"),
    )
    return classify_task(text)


def queue_load_by_model():
    """Jobs queued or running per model — the queuing signal for selection."""
    load = {}
    for job in queue_all():
        if job.get("status") in ("queued", "running"):
            model = canonical_model(job.get("model") or "")
            load[model] = load.get(model, 0) + 1
    return load


def load_circuits():
    d = load_json(CIRCUIT_PATH, {"version": 1, "models": {}})
    if not isinstance(d, dict) or not isinstance(d.get("models"), dict):
        d = {"version": 1, "models": {}}
    return d


def _circuit_record_locked(model, ok):
    model = canonical_model(model)
    d = load_circuits()
    now = datetime.now(PACIFIC)
    entry = d["models"].setdefault(model, {"events": [], "open_until": None})
    events = [e for e in entry.get("events", [])
              if now - datetime.fromisoformat(e["ts"]) < timedelta(hours=1)]
    events.append({"ts": now.isoformat(), "ok": bool(ok)})
    entry["events"] = events[-20:]
    recent = entry["events"][-5:]
    if len(recent) >= 4 and sum(1 for e in recent if not e["ok"]) >= 3 \
            and sum(1 for e in recent if e["ok"]) <= 1:
        entry["open_until"] = (now + timedelta(minutes=5)).isoformat()
        entry["reason"] = "recent failure rate too high"
    d["models"][model] = entry
    save_json(CIRCUIT_PATH, d)


def circuit_open(model):
    d = load_circuits()
    entry = d["models"].get(canonical_model(model)) or {}
    try:
        return datetime.fromisoformat(entry.get("open_until") or "") > datetime.now(PACIFIC)
    except (TypeError, ValueError):
        return False


def circuit_snapshot():
    d = load_circuits()
    now = datetime.now(PACIFIC)
    out = {}
    for model, entry in d.get("models", {}).items():
        try:
            open_now = datetime.fromisoformat(entry.get("open_until") or "") > now
        except (TypeError, ValueError):
            open_now = False
        if open_now:
            out[model] = entry
    return out


# ---------- handoff delivery availability (controller v1) ----------

_DELIVERY_MODES = ("notify", "inject", "push")
_DELIVERY_TRUTHY = ("1", "true", "on", "yes")


def _env_truthy(name, environment=None):
    env = os.environ if environment is None else environment
    value = env.get(name)
    return bool(value) and value.strip().lower() in _DELIVERY_TRUTHY


def sensitive_mode(environment=None):
    """True when cowcat.ai's Sensitive mode is active for this process.

    The app exports COWCAT_AI_SENSITIVE=1 to every dispatcher subprocess.
    Sensitive mode permits only on-device models and models on a fully
    LAN-only server; WAN APIs and WAN models are refused, and no caller flag
    or explicit model can widen it.
    """
    return _env_truthy("COWCAT_AI_SENSITIVE", environment)


def _sensitive_allows(provider, entry):
    """Sensitive mode predicate: on-device or fully LAN-only — never WAN.

    - On-device: lmstudio-local with privacy == "local" (LM Studio on this Mac).
    - LAN-only: a llama-swap server whose EVERY configured URL is a loopback,
      private-range or LAN-only (.local/.lan/.home.arpa) address.

    Everything else is WAN and refused: Gemini, LM Studio Cloud, open-network
    providers, public endpoints, llama-swap servers with any tunnel/public URL,
    and LM Link peers (LM Link can relay over the internet, so a peer cannot be
    proven LAN-only from here).
    """
    if provider == "llamaswap" and isinstance(entry, dict):
        sid = entry.get("server") or ""
        server = _llamaswap_server_by_id(sid)
        return bool(server and _llamaswap_server_is_lan(server))
    return _privacy_allows(provider, "this-device", entry)


def sensitive_refusal(provider, entry, model=None):
    """Failure detail when Sensitive mode forbids a provider/model, else None."""
    if _sensitive_allows(provider, entry):
        return None
    shown = model or (entry.get("name") or entry.get("id")
                      if isinstance(entry, dict) else model) or "model"
    return ("model %s is %s; refused by sensitive mode "
            "(on-device or LAN-only only; WAN blocked)"
            % (shown, provider or "unknown"))


def available_deliveries(environment=None):
    """Delivery modes the current consumers can honor right now.

    notify is the universal floor (always available). inject/push depend on
    app-side consumer flags: the app sets COWCAT_AI_DELIVERY_INJECT /
    COWCAT_AI_PUSH_WATCH when its injection loop / push watcher are running.
    Idle-vs-busy is a delivery-time decision and never gates availability.
    """
    return {"notify": True,
            "inject": _env_truthy("COWCAT_AI_DELIVERY_INJECT", environment),
            "push": _env_truthy("COWCAT_AI_PUSH_WATCH", environment)}


def _submit_controller(args):
    """One identity for both the dedupe comparison and the envelope, so a
    submission can never store one controller and compare against another."""
    return getattr(args, "controller", None) or \
        getattr(args, "workspace", None) or workspace_label()


def handoff_envelope(controller, requested_delivery):
    """The controller envelope stamped on a queue job. The request is
    immutable; an unavailable mode is honored as notify and recorded as an
    event (delivery_state transitions are owned by the terminal/claim paths)."""
    events = []
    if not available_deliveries().get(requested_delivery):
        events.append({"ts": now_iso(), "kind": "fallback",
                       "detail": "requested %s unavailable" % requested_delivery})
    return {"controller": controller,
            "requested_delivery": requested_delivery,
            "delivery_state": "waiting",
            "delivered_via": None,
            "events": events}


# ---------- commands: dispatch ----------

def _evals_by_model():
    by = {}
    for e in load_json(EVALS_PATH, []):
        if isinstance(e, dict) and e.get("model"):
            by.setdefault(canonical_model(e["model"]), []).append(e)
    return by


def _norm_model(text):
    """Loose model identity: lowercase alphanumerics only."""
    return "".join(ch for ch in str(text).lower() if ch.isalnum())


def _is_primary(ident, primary):
    """True when the dispatcher candidate is the user's conversation model.
    Compares exact ids, then a loose key/path match (e.g.
    local:lmstudio-community/Qwen3-14B-MLX-4bit vs lmstudio:qwen3-14b-mlx)."""
    if ident == primary:
        return True
    a = _norm_model(ident.split(":")[-1].split("/")[-1])
    b = _norm_model(primary.split(":")[-1].split("/")[-1])
    if not a or not b:
        return False
    return a == b or a.startswith(b) or b.startswith(a)


def _primary_model_ident():
    """The primary interaction model, exported by the app (ChatModel) so the
    dispatcher never hands subtasks back to the conversation model."""
    raw = os.environ.get("MODEL_ROUTER_PRIMARY_MODEL", "").strip()
    if not raw:
        return None
    if raw.startswith("models/"):
        return raw
    if raw.startswith("gemini:"):
        return "models/" + raw.split(":", 1)[1]
    if raw.startswith("lmstudio:"):
        return "local:" + raw.split(":", 1)[1]
    return raw


def _primary_llamaswap_server(primary=None):
    """The llama-swap server hosting the primary conversation model, if any.

    llama-swap serves one model at a time per server: loading a model for a
    queue worker swaps out whatever is loaded, so any worker on the primary's
    server evicts/interrupts the user's conversation model mid-turn. The whole
    server is reserved for the primary while it hosts the conversation model."""
    if primary is None:
        primary = _primary_model_ident()
    parts = str(primary or "").split(":")
    if len(parts) >= 3 and parts[0] == "llamaswap" and parts[1]:
        return parts[1]
    return None


def _is_primary_llamaswap_server(provider, entry, primary=None):
    """True when a candidate model lives on the primary's llama-swap server."""
    server = _primary_llamaswap_server(primary)
    if not server or provider != "llamaswap":
        return False
    entry = entry or {}
    if (entry.get("server") or "") == server:
        return True
    ident = entry.get("name") or entry.get("id") or ""
    parts = str(ident).split(":")
    return len(parts) >= 3 and parts[0] == "llamaswap" and parts[1] == server


def _primary_server_refusal(reg, selector, primary=None):
    """Refusal text when `selector` targets the primary's llama-swap server.

    Returns None when the selector is not on the reserved server or when the
    primary model is not a llama-swap model (nothing reserved)."""
    if not selector:
        return None
    server = _primary_llamaswap_server(primary)
    if not server:
        return None
    provider, entry = _registry_model(reg, selector)
    if provider is None and not str(selector).startswith("llamaswap:%s:" % server):
        return None
    if provider is not None and provider != "llamaswap":
        return None
    if provider is None:
        entry = {"server": server}  # unregistered id naming the reserved server
    if not _is_primary_llamaswap_server("llamaswap", entry, primary):
        return None
    return ("%s is on llama-swap server '%s', which serves the primary "
            "conversation model and swaps models on demand; that server is "
            "reserved for the primary — pick another model"
            % (selector, server))


_PRIVACY_DOMAINS = ("this-device", "trusted-LAN", "wan-allowed")


def _privacy_allows(provider, domain, model=None):
    """Provider/model are allowed under a privacy domain.

    - wan-allowed: any egress.
    - this-device: an actually-on-device model (lmstudio-local AND privacy
      'local').
    - trusted-LAN: on-device models, LM Link peers, and self-hosted llama.cpp
      servers reachable over a loopback/LAN address. These are secure LAN
      connections to hardware you own — not WAN egress."""
    domain = (domain or "wan-allowed")
    if domain == "wan-allowed":
        return True
    if provider == "lmstudio-local":
        priv = (model.get("privacy") if isinstance(model, dict) else "") or ""
        if domain == "this-device":
            return priv == "local"
        if domain == "trusted-LAN":
            return priv in ("local", "remote")
        return False
    if provider == "llamaswap" and domain == "trusted-LAN":
        sid = (model.get("server") if isinstance(model, dict) else "") or ""
        return _llamaswap_server_is_lan(_llamaswap_server_by_id(sid))
    return False


def cmd_dispatch(args):
    # Local and LM Link models must be visible (and JIT-loadable) before any
    # routing decision is made. Best-effort: a dead server never blocks this.
    local_wake = wake_local()
    sensitive = sensitive_mode()
    try:
        sync_local_inventory()
        # Sensitive mode filters llama-swap to LAN-only servers inside the
        # sync; a WAN server is never contacted.
        sync_llamaswap_inventory()
    except Exception:  # noqa: BLE001 - routing must still work
        pass
    reg = load_registry_strict()
    state = load_state()
    rt = load_runtime()
    bounds = bounds_config()
    mine = args.workspace or workspace_label()
    primary = _primary_model_ident()
    # Blacklist entries are written in whatever form the caller used (often a
    # bare name); registry ids carry `models/`. Canonicalize both sides or a
    # blacklisted model stays selectable.
    blacklisted = blacklist_models(rt)
    # Autoswitch passes the models a job has already tried; they must never win
    # the re-rank that picks the replacement.
    excluded_models = {canonical_model(part.strip())
                       for part in str(getattr(args, "exclude", "") or "").split(",")
                       if part.strip()}
    excluded = excluded_devices(reg)
    evals = _evals_by_model()
    billing_active = bool(reg.get("billing_active"))

    # Mobile mode routes for speed: force latency-sensitive scoring.
    mobile = mobile_mode(args)
    if mobile and not getattr(args, "latency_sensitive", False):
        args.latency_sensitive = True
    policy_name = getattr(args, "policy", "balanced") or "balanced"
    policy_modes = reg.get("policy_modes") or {}
    weights = policy_modes.get(policy_name) or policy_modes.get("balanced") or {
        "quality": 1.0, "success": 1.0, "latency": 0.6,
        "cost": 1.0, "privacy": 0.4, "diversity": 0.5}
    task_class = classify_task(args.task)
    thinking_budget, thinking_explicit = resolve_thinking_budget(None, task_class)
    needs = {n.strip().lower() for n in (getattr(args, "needs", "") or "").split(",")
             if n.strip()}
    if task_class == "vision":
        needs.add("vision")
    estimated_tokens = max(1, len(args.task) // 4)
    if estimated_tokens > 100_000:
        needs.add("long-context")
    private_only = (bool(getattr(args, "private_only", False))
                    or policy_name == "private")
    privacy_domain = getattr(args, "privacy", None) or "wan-allowed"
    # Sensitive mode clamps to trusted-LAN (on-device + fully LAN-only) and
    # never widens. An explicit this-device stays stricter. WAN is never
    # admitted: the candidate loop uses _sensitive_allows below.
    if sensitive and privacy_domain != "this-device":
        privacy_domain = "trusted-LAN"
    if private_only:
        privacy_domain = "this-device"
    risk = getattr(args, "risk", "normal") or "normal"
    callable_only = bool(getattr(args, "callable_only", False))
    allow_lite_high = bool(getattr(args, "allow_lite_high", False))
    minimums = reg.get("task_minimums") or {}
    floor = minimums.get(task_class, "lite")
    if args.complexity == "high":
        floor = minimums.get("_high_complexity", "standard")
    class_rank = {"lite": 0, "standard": 1, "strong": 2}

    fp = task_fingerprint(args.task)
    all_open = open_tasks(load_tasks())
    others = [t for t in all_open if t.get("ws") != mine]
    dups = [t for t in others if t.get("fingerprint") == fp]

    cands = []
    circuit_skipped = []
    rejected = {}
    live_local = _live_local_models(reg)
    load_map = queue_load_by_model()
    for provider in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                     "llamaswap", "copilot"):
        for m in (reg.get(provider) or {}).get("models", []):
            # Check selectability per model: `m` is the current model here, not a
            # stale leftover from the previous provider (which made open-net
            # silently un-routable whenever the last non-open-net model lacked a
            # key). Open-net models without a key stay hidden.
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            ident = m.get("name") or m.get("id")
            if canonical_model(ident) in blacklisted:
                rejected[ident] = "blacklisted"
                continue
            if excluded_models and canonical_model(ident) in excluded_models:
                rejected[ident] = "already tried (autoswitch)"
                continue
            if (m.get("kind") or "chat") != "chat":
                rejected[ident] = "not a chat model (%s)" % (m.get("kind") or "chat")
                continue
            if circuit_open(ident):
                circuit_skipped.append(ident)
                continue
            if sensitive:
                allowed_here = _sensitive_allows(provider, m)
                if allowed_here and privacy_domain == "this-device":
                    allowed_here = _privacy_allows(provider, "this-device", m)
                reason = ("privacy domain this-device"
                          if privacy_domain == "this-device"
                          else "sensitive mode: privacy domain trusted-LAN "
                               "(WAN blocked)")
            else:
                allowed_here = _privacy_allows(provider, privacy_domain, m)
                reason = "privacy domain %s" % privacy_domain
            if not allowed_here:
                rejected[ident] = reason
                continue
            if provider == "lmstudio-local" and model_excluded(m, excluded):
                rejected[ident] = "excluded device"
                continue
            # A peer that is not connected cannot serve the model: never rank it,
            # or dispatch hands back an id the server answers with 400.
            if provider == "lmstudio-local" and not _local_model_live(m, live_local):
                rejected[ident] = ("no local chat model loaded"
                                   if live_local == set()
                                   else "device disconnected")
                continue
            fam = m.get("family") or family_of(ident)
            tier = m.get("tier", "free")
            if tier in ("paid", "gated") and not paid_enabled():
                rejected[ident] = "paid disabled (shared toggle off)"
                continue
            if primary and _is_primary(ident, primary):
                rejected[ident] = "primary conversation model"
                continue
            if _is_primary_llamaswap_server(provider, m, primary):
                rejected[ident] = ("primary model's llama-swap server (%s)"
                                   % _primary_llamaswap_server(primary))
                continue
            if provider == "gemini":
                lim = effective_limits(reg, fam)
                df = day_family(state, pacific_today(), fam)
                rpd, tpd = lim.get("rpd"), lim.get("tpd_input")
                cap_on = daily_token_cap_enabled(bounds, fam, "gemini")
                used_in = _capped_family_input_tokens(df, bounds, fam)
                if (rpd is not None and df.get("requests", 0) >= rpd) or \
                        (cap_on and tpd and used_in >= tpd):
                    rejected[ident] = "daily budget exhausted"
                    continue
            elif provider == "llamaswap" \
                    and not llamaswap_server_reachable(m.get("server")):
                rejected[ident] = "llama-swap offline"
                continue
            elif provider in ("lmstudio-local", "lmstudio-cloud") \
                    and not _lmstudio_reachable():
                rejected[ident] = "LM Studio offline"
                continue
            # Transport, not a vendor requirement: `call` speaks the Gemini
            # API, `openai-call` speaks the OpenAI chat API and picks the
            # endpoint per model (LM Studio, llama-swap, open-network). The
            # router executes every model it selects, so a primary agent is
            # never forced through LM Studio's adapter.
            execution = "gemini-call" if provider == "gemini" else "openai-compatible"
            router_callable = True
            transport = {
                "subcommand": "call" if provider == "gemini" else "openai-call",
                "endpoint": ("lmstudio" if provider.startswith("lmstudio")
                             else provider),
            }
            queue_executable = True
            if callable_only and not queue_executable:
                rejected[ident] = "not queue-executable"
                continue
            cap_class = m.get("capability_class", "standard")
            if class_rank.get(cap_class, 1) < class_rank.get(floor, 0) \
                    and not allow_lite_high:
                rejected[ident] = "capability floor (%s < %s)" % (cap_class, floor)
                continue
            # Capability claims combine provider metadata with fresh learned
            # measurements. Only an explicit False rejects: unknown means the
            # provider did not publish the capability (Groq/HF/NVIDIA omit
            # supported_parameters), and treating unknown as false locked whole
            # providers out of first-class dispatch. Unknown candidates are
            # admitted but ranked below verified ones; real outcomes teach the
            # capability store below.
            caps = dict(m.get("capabilities") or {})
            caps_sources = dict(m.get("capability_sources") or {})
            for _cap in ("vision", "tools", "json"):
                _learned = learned_capability(ident, _cap)
                if _learned is not None:
                    caps[_cap] = _learned
                    caps_sources[_cap] = "measured"
            if "vision" in needs and caps.get("vision") is False:
                rejected[ident] = "vision required"
                continue
            if "tools" in needs and caps.get("tools") is False:
                rejected[ident] = "tools required"
                continue
            if "json" in needs and caps.get("json") is False:
                rejected[ident] = "structured output required"
                continue
            context = int(m.get("context") or 0)
            if "long-context" in needs and context < estimated_tokens:
                rejected[ident] = "context too small"
                continue
            privacy = m.get("privacy", "hosted")
            if private_only and privacy != "local":
                rejected[ident] = "private-only policy"
                continue
            if provider == "gemini":
                eff = effective_limits(reg, fam)
                rpd = eff.get("rpd")
                used = day_family(state, pacific_today(), fam)["requests"]
                if rpd == 0:
                    rejected[ident] = "zero quota on current tier"
                    continue
                if rpd is not None and used >= rpd:
                    rejected[ident] = "daily quota exhausted"
                    continue
            if tier in ("gated", "paid") and provider == "gemini":
                if args.priority != "high" or not billing_active:
                    rejected[ident] = "gate/billing"
                    continue
            score = {"free": 0.0, "paid": 20.0, "gated": 60.0}.get(tier, 30.0)
            score *= max(0.4, float(weights.get("cost", 1.0)))
            rationale = []
            if tier in ("gated", "paid") and provider == "gemini":
                score += 20.0
                rationale.append("PAID: approval poll required")
            if args.complexity in ("low", "medium") and tier == "paid":
                score += 15.0 * float(weights.get("cost", 1.0))
                rationale.append("%s complexity: free-first" % args.complexity)
            lat = day_family(state, pacific_today(), fam).get("lat") or {}
            avg_lat = (lat["sum"] / lat["n"]) if lat.get("n") else None
            speed = m.get("speed", "balanced")
            speed_penalty = {"fast": 0.0, "balanced": 3.0, "slow": 8.0}.get(speed, 4.0)
            score += speed_penalty * float(weights.get("latency", 0.6))
            if args.latency_sensitive:
                if speed == "fast":
                    score -= 5.0 * float(weights.get("latency", 0.6))
                    rationale.append("fast class")
                elif avg_lat and avg_lat > 30:
                    score += 10.0 * float(weights.get("latency", 0.6))
                    rationale.append("learned slow (%.0fs)" % avg_lat)
            if avg_lat is not None:
                score += min(10.0, avg_lat / 10.0) * float(weights.get("latency", 0.6))
            entry = price_for(reg, ident, fam)
            rate = None
            if provider == "copilot":
                # Included in the GitHub plan: cost is known $0, matching
                # compute_cost, even when a custom registry omits pricing.
                rate = 0.0
            if entry and entry.get("in_per_mtok") is not None:
                try:
                    rate = (float(entry["in_per_mtok"])
                            + float(entry.get("out_per_mtok") or 0) / 4.0)
                except (TypeError, ValueError):
                    rate = None   # malformed price is unknown, not fatal
            if rate is not None:
                if provider == "gemini" and not billing_active:
                    rate = 0.0
                score += min(10.0, rate) * float(weights.get("cost", 1.0))
            elif provider not in ("lmstudio-local", "llamaswap"):
                score += 8.0 * float(weights.get("cost", 1.0))
                rationale.append("price unknown")
            stats = quality_stats(evals.get(canonical_model(ident), []), task_class)
            score -= (stats["avg_quality"] - 3.0) * 2.4 * float(weights.get("quality", 1.0))
            score -= (stats["success_rate"] - 0.5) * 10.0 * float(weights.get("success", 1.0))
            if stats["n"]:
                rationale.append("quality %.1f success %.0f%% n=%d"
                                 % (stats["avg_quality"], stats["success_rate"] * 100,
                                    stats["n"]))
            # Observed outcomes recorded by the queue itself: the model that
            # actually finishes this kind of work outranks the one that merely
            # looks good on paper.
            fit = fitness_stats(canonical_model(ident), task_class)
            if fit["n"] >= 3:
                score -= (fit["success"] - 0.5) * 9.0 * float(weights.get("success", 1.0))
                score += (fit["empty_rate"] * 5.0
                          + fit["truncation_rate"] * 4.0) * float(weights.get("quality", 1.0))
                if fit["p95_latency"]:
                    # p95 latency is the timeout statistic: a model whose slow
                    # tail runs many minutes must lose clearly, not by a capped
                    # 10 points. The old cap let a 20+ min p95 model stay
                    # primary and then burn a 2 h worker_timeout on LAN jobs.
                    score += min(40.0, fit["p95_latency"] / 5.0) \
                        * float(weights.get("latency", 0.5))
                    if fit["p95_latency"] >= 600:
                        rationale.append("very slow observed p95 %.0fs"
                                         % fit["p95_latency"])
                rationale.append("observed %.0f%% ok n=%d empty %.0f%% p95 %.0fs"
                                 % (fit["success"] * 100, fit["n"],
                                    fit["empty_rate"] * 100, fit["p95_latency"] or 0))
            if fit["n"] < 5:
                # Exploration bonus: an under-sampled model must still get tried.
                score -= 1.5 * (1.0 - fit["n"] / 5.0)
            load_now = load_map.get(canonical_model(ident), 0)
            if load_now:
                score += min(6.0, load_now * 1.5)
                rationale.append("queue load %d" % load_now)
                if load_now >= int(m.get("max_concurrency") or 1):
                    score += 6.0
                    rationale.append("saturated")
            strengths = set(m.get("strengths") or [])
            if task_class in strengths:
                score -= 4.0 * float(weights.get("quality", 1.0))
                rationale.append("%s fit" % task_class)
            elif task_class != "chat":
                score += 2.0
            # Capability class fits the task's complexity: prefer strong models
            # for hard work and lite models for easy work. This is metadata
            # routing, not just a floor -- a strong model must outrank a fast one
            # when the task is high complexity.
            cc_rank = class_rank.get(m.get("capability_class", "standard"), 1)
            if args.complexity == "high":
                score -= 3.0 * (cc_rank - 1) * float(weights.get("quality", 1.0))
                if cc_rank >= 2:
                    rationale.append("strong for high complexity")
            elif args.complexity == "low":
                score += 1.5 * (cc_rank - 1) * float(weights.get("latency", 0.6))
                if cc_rank <= 0:
                    rationale.append("lite for low complexity")
            # A model that specializes in this exact task class (e.g. a coder
            # model for code) beats a general model that merely lists it as a
            # strength. This is the metadata signal that distinguishes them.
            if m.get("specialty") and m.get("specialty") == task_class:
                score -= 2.5 * float(weights.get("quality", 1.0))
                rationale.append("specialty %s" % task_class)
            # An LM Link peer under trusted-LAN is a secure connection to your
            # own device: treat its privacy like on-device (no WAN penalty).
            _lsw_srv = (_llamaswap_server_by_id(m.get("server"))
                        if provider == "llamaswap" else None)
            trusted_peer = (privacy_domain == "trusted-LAN" and (
                (provider == "lmstudio-local" and privacy == "remote")
                or (provider == "llamaswap" and _llamaswap_server_is_lan(_lsw_srv))))
            if privacy == "local" or trusted_peer:
                score -= 3.0 * float(weights.get("privacy", 0.4))
                rationale.append("local privacy" if privacy == "local"
                                 else "trusted-LAN peer")
            elif private_only:
                continue
            else:
                score += 1.0 * float(weights.get("privacy", 0.4))
            if risk == "high" and tier == "free" and provider == "lmstudio-cloud":
                score -= 2.0
            # Unknown capability is admissible but unverified: prefer a model
            # whose provider metadata or a past measurement confirms the need.
            for _cap in ("vision", "tools", "json"):
                if _cap in needs and caps.get(_cap) is None:
                    score += 2.0 * float(weights.get("quality", 1.0))
                    rationale.append("%s capability unverified" % _cap)
            cands.append({"model": ident, "provider": m.get("provider") or provider,
                          "family": fam,
                          "tier": tier, "score": round(score, 1),
                          "execution": execution,
                          "router_callable": router_callable,
                          "transport": transport,
                          "queue_executable": queue_executable,
                          "capability_class": cap_class,
                          "capability_sources": caps_sources or None,
                          "speed": speed, "context": context, "privacy": privacy,
                          "strengths": sorted(strengths),
                          "avg_quality": stats["avg_quality"],
                          "success_rate": stats["success_rate"],
                          "samples": stats["n"],
                          "observed": {"n": fit["n"], "success": fit["success"],
                                       "empty_rate": fit["empty_rate"],
                                       "truncation_rate": fit["truncation_rate"],
                                       "p50_latency": fit["p50_latency"],
                                       "p95_latency": fit["p95_latency"]},
                          "queue_load": load_now,
                          "rationale": "; ".join(rationale) or "policy default"})
    if not cands:
        detail = "no eligible models after capability/quota/circuit filtering"
        if policy_name == "private":
            detail += link_served_note(reg)
        fail(EXIT_FAIL, "no_eligible_models", detail,
             task=args.task[:200], needs=sorted(needs),
             policy=policy_name, rejected=rejected)
    # Default order: free before paid (the policy ladder), then your own
    # hardware (LM Studio local / llama-swap) ahead of hosted providers. All
    # hosted providers are peers: the model score decides between them, not
    # which API family they belong to.
    tier_rank = {"free": 0, "paid": 1, "gated": 1}
    # Self-hosted llama.cpp servers (llama-swap hosts, LAN llama-servers) rank
    # alongside LM Studio local: they are your own hardware, so the model score
    # (capability/strength/specialty/price) decides between them, not provider.
    provider_rank = {"lmstudio-local": 0, "llamaswap": 0,
                     "lmstudio-cloud": 1, "open-net": 1, "gemini": 1,
                     "copilot": 1}
    cands.sort(key=lambda c: (tier_rank.get(c["tier"], 1),
                              provider_rank.get(c["provider"], 9),
                              c["score"], c["model"]))
    primary = cands[0]
    # Prefer a diverse fallback chain: different provider/family first.
    fallbacks = []
    seen = {(primary["provider"], primary["family"])}
    for c in cands[1:]:
        key = (c["provider"], c["family"])
        if key in seen:
            continue
        fallbacks.append(c)
        seen.add(key)
        if len(fallbacks) >= 3:
            break
    for c in cands[1:]:
        if len(fallbacks) >= 3:
            break
        if c not in fallbacks:
            fallbacks.append(c)
    if primary["tier"] != "free" and all(f["tier"] != "free" for f in fallbacks):
        best_free = next((c for c in cands[1:] if c["tier"] == "free"), None)
        if best_free and best_free not in fallbacks:
            fallbacks = (fallbacks[:2] + [best_free]) if len(fallbacks) >= 3 \
                else fallbacks + [best_free]
    profile = {"task_class": task_class, "needs": sorted(needs),
               "estimated_tokens": estimated_tokens,
               "private_only": private_only, "risk": risk,
               "policy": policy_name, "capability_floor": floor}
    warnings = []
    if sensitive and primary.get("privacy") != "local":
        warnings.append(
            "Sensitive mode: %s is on your LAN, not on this Mac — it is "
            "allowed as LAN-only, and prompts stay on your local network"
            % primary["model"])
    # Own-hardware tiers (This Mac / own LAN servers) are exempt: they are
    # free because the user owns the hardware, not because a hosted provider
    # caps them. Warning on every local high-complexity route was pure noise
    # (95 of 200 recent routes, strong-class models included). A free-tier
    # hosted model rated strong was deliberately chosen for the task, so warn
    # only when a hosted free-tier model below strong carries a
    # high-complexity task.
    own_hardware = primary.get("provider") in ("lmstudio-local", "llamaswap")
    if (primary["tier"] == "free" and args.complexity == "high"
            and not own_hardware
            and primary.get("capability_class") != "strong"):
        warnings.append("high-complexity task routed to a free-tier model; verify quality")
    if primary.get("capability_class") == "lite" and args.complexity == "high":
        warnings.append("capability floor overridden: lite model on high-complexity task")
    result = {"schema": 1, "protocol": "dispatcher",
              "local_wake": local_wake,
              "generated": now_iso(), "workspace": mine,
              "task": args.task[:300], "complexity": args.complexity,
              "priority": args.priority, "latency_sensitive": args.latency_sensitive,
              "policy": policy_name, "profile": profile,
              "mobile": mobile, "sensitive": sensitive, "warnings": warnings,
              "primary": primary, "fallbacks": fallbacks,
              "thinking_budget": thinking_budget,
              "thinking_default": bool(thinking_budget is not None
                                       and not thinking_explicit),
              "candidates_considered": len(cands),
              "circuit_open": circuit_skipped,
              "rejected": rejected,
              "other_workspaces_inflight": [
                  {"ws": t.get("ws"), "task": t.get("task"), "model": t.get("model"),
                   "since": t.get("started"), "id": t.get("id")} for t in others],
              "duplicates": [t.get("id") for t in dups],
              "duplicate_blocked": bool(dups) and not args.allow_duplicate}
    with state_lock():
        dlog = load_json(DISPATCH_LOG_PATH, [])
        dlog.append(result)
        save_json(DISPATCH_LOG_PATH, dlog[-200:])
    if args.json:
        print(json.dumps(result, indent=2))
    else:
        p = result["primary"]
        print("POLICY  : %s · task=%s · chars=%d · needs=%s"
              % (policy_name, task_class, estimated_tokens,
                 ",".join(sorted(needs)) or "-"))
        if thinking_budget is not None:
            print("THINKING: off (code task default; pass thinking_budget > 0 to override)")
        else:
            print("THINKING: model default")
        print("PRIMARY : %s [%s/%s/%s] score=%.1f — %s"
              % (p["model"], p["provider"], p["tier"], p["capability_class"],
                 p["score"], p["rationale"]))
        for warning in warnings:
            print("WARNING : " + warning)
        for f in result["fallbacks"]:
            print("FALLBACK: %-60s [%s] score=%.1f — %s"
                  % (f["model"], f["tier"], f["score"], f["rationale"]))
        for o in result["other_workspaces_inflight"]:
            print("IN-FLIGHT elsewhere: %s — %s (model=%s since %s, id=%s)"
                  % (o["ws"], (o["task"] or "?")[:80], o["model"] or "-",
                     (o["since"] or "")[:19], o["id"]))
    if result["duplicate_blocked"]:
        print("DUPLICATE WORK: an identical task is in flight elsewhere; pass"
              " --allow-duplicate to override.", file=sys.stderr)
        return 3
    return 0


# ---------- commands: task lifecycle ----------

LEASE_HOURS = 4


def cmd_announce(args):
    ws = args.workspace or workspace_label()
    msg = ""
    task_id = None
    with state_lock():
        store = load_tasks()
        tasks = store.setdefault("tasks", {})
        if args.event == "start":
            private = bool(getattr(args, "private", False))
            display_task = "" if private else (args.task or "")
            fp = task_fingerprint(args.task or "")
            dups = [t for t in tasks.values()
                    if t.get("status") == "open" and t.get("fingerprint") == fp]
            if dups and not args.force:
                fail(EXIT_TASK, "duplicate_work",
                     "an identical task is already open; pass --force to start anyway",
                     duplicates=[{"ws": d.get("ws"), "id": d.get("id")}
                                 for d in dups])
            tid = None
            while tid is None or tid in tasks:
                tid = secrets.token_hex(4)
            now = datetime.now(PACIFIC)
            task_id = tid
            tasks[tid] = {"id": tid, "ws": ws, "task": display_task[:200],
                          "private": private,
                          "model": args.model or "", "note": args.note or "",
                          "status": "open", "started": now.isoformat(),
                          "finished": None, "heartbeat": now.isoformat(),
                          "lease_expires": (now + timedelta(hours=LEASE_HOURS)).isoformat(),
                          "fingerprint": fp}
            save_tasks(store)
            add_activity(ws, "start", task=display_task, model=args.model or "",
                         note=args.note or "", tid=tid)
            msg = ("announced [%s] start — private task (task id: %s)" % (ws, tid)
                   if private else
                   "announced [%s] start — %s (task id: %s)" % (ws, args.task or "", tid))
            if dups:
                msg += "\nWARNING: identical task already in flight: %s" \
                    % ", ".join("%s/%s" % (d.get("ws"), d.get("id")) for d in dups)
        elif args.event in ("finish", "fail", "heartbeat"):
            target = tasks.get(getattr(args, "task_id", None) or "")
            if target is None and args.task:
                for t in reversed(list(tasks.values())):
                    if t.get("status") == "open" and t.get("ws") == ws \
                            and t.get("task") == (args.task or "")[:200]:
                        target = t
                        break
            if target is None:
                fail(EXIT_TASK, "task_not_found",
                     "no matching open task (pass --id or the exact --task)")
            if target.get("status") != "open":
                fail(EXIT_TASK, "task_closed",
                     "task %s is already %s" % (target.get("id"),
                                                 target.get("status")))
            if target.get("ws") != ws and not args.force:
                fail(EXIT_TASK, "task_not_owner",
                     "task %s belongs to workspace '%s' (use --force to override)"
                     % (target.get("id"), target.get("ws")))
            task_id = target["id"]
            now = datetime.now(PACIFIC)
            if args.event == "heartbeat":
                target["heartbeat"] = now.isoformat()
                target["lease_expires"] = (now + timedelta(hours=LEASE_HOURS)).isoformat()
                save_tasks(store)
                add_activity(ws, "heartbeat", task=target.get("task", ""),
                             model=target.get("model", ""), tid=target["id"])
                msg = "heartbeat [%s] — %s (task id: %s, lease extended %dh)" \
                    % (ws, target.get("task", ""), target["id"], LEASE_HOURS)
            else:
                target["status"] = "done" if args.event == "finish" else "failed"
                target["finished"] = now.isoformat()
                save_tasks(store)
                add_activity(ws, args.event, task=target.get("task", ""),
                             model=target.get("model", ""),
                             note=args.note or "", tid=target["id"])
                msg = "announced [%s] %s — %s (task id: %s)" \
                    % (ws, args.event, target.get("task", ""), target["id"])
        else:  # note
            add_activity(ws, "note", task=args.task or "",
                         model=args.model or "", note=args.note or "")
            msg = "announced [%s] note — %s" % (ws, args.task or args.note or "")
    if getattr(args, "json", False):
        print(json.dumps({"schema": 1, "event": args.event, "workspace": ws,
                          "task_id": task_id, "message": msg}, indent=2))
    else:
        print(msg)
    return 0


def cmd_decision(args):
    if args.approves < 0 or args.denies < 0:
        fail(EXIT_FAIL, "decision", "poll counts must be >= 0")
    if not args.topic.strip():
        fail(EXIT_FAIL, "decision", "--topic must be non-empty")
    ws = args.workspace or workspace_label()
    record = {"ts": now_iso(), "topic": args.topic.strip(),
              "approves": args.approves, "denies": args.denies,
              "used_paid_gemini": bool(args.used), "note": args.note or "",
              "ws": ws}
    with state_lock():
        state = load_state()
        day = state["days"].setdefault(pacific_today(), {"families": {}, "decisions": []})
        decs = day.setdefault("decisions", [])
        decs.append(record)
        day["decisions"] = decs[-50:]
        save_json(STATE_PATH, state)
    if getattr(args, "json", False):
        print(json.dumps({"schema": 1, "decision": record}, indent=2))
    else:
        print("decision recorded for: %s" % args.topic.strip())
    return 0


def cmd_feedback(args):
    quality = args.quality
    if quality is not None and not (1 <= quality <= 5):
        fail(EXIT_FAIL, "feedback", "--quality must be 1..5")
    model = args.model
    if not model and args.task_id:
        t = load_tasks().get("tasks", {}).get(args.task_id)
        model = (t or {}).get("model")
    if not model:
        fail(EXIT_FAIL, "feedback", "Provide --model or a valid --task-id")
    model = canonical_model(model)
    task_class = getattr(args, "task_class", None)
    if not task_class and args.task_id:
        t = load_tasks().get("tasks", {}).get(args.task_id) or {}
        if t.get("task"):
            task_class = classify_task(t.get("task"))
    success = None
    if args.success is not None:
        success = args.success.lower() in ("1", "true", "yes")
    with state_lock():
        evals = load_json(EVALS_PATH, [])
        if not isinstance(evals, list):
            evals = []
        evals.append({"ts": now_iso(), "task_id": args.task_id or "",
                      "model": model, "ws": args.workspace or workspace_label(),
                      "success": success, "quality": quality,
                      "task_class": task_class,
                      "note": args.note or ""})
        save_json(EVALS_PATH, evals[-2000:])
        if success is not None:
            _circuit_record_locked(model, success)
    print("feedback recorded for %s%s" % (model, (" (task %s)" % args.task_id)
                                          if args.task_id else ""))
    return 0


def cmd_quality(args):
    by = _evals_by_model()

    def summarize(es):
        qs = [e.get("quality") for e in es if isinstance(e.get("quality"), int)]
        succ = [e.get("success") for e in es if e.get("success") is not None]
        return {"n": len(es),
                "avg_quality": round(sum(qs) / len(qs), 2) if qs else None,
                "success_rate": round(sum(1 for s in succ if s) / len(succ), 2)
                if succ else None}

    if args.json:
        out = {}
        for m, es in by.items():
            row = summarize(es)
            groups = {}
            for e in es:
                tc = e.get("task_class") or "unscoped"
                groups.setdefault(tc, []).append(e)
            row["by_task_class"] = {tc: summarize(items)
                                    for tc, items in sorted(groups.items())}
            out[m] = row
        print(json.dumps(out, indent=2))
        return 0
    if not by:
        print("no feedback recorded yet (router.py feedback --model M --quality 1..5)")
        return 0
    for m in sorted(by):
        es = by[m]
        row = summarize(es)
        print("  %-60s n=%-3d avg_q=%s success=%s"
              % (m, row["n"],
                 ("%.2f" % row["avg_quality"]) if row["avg_quality"] is not None else "-",
                 ("%.0f%%" % (100 * row["success_rate"])) if row["success_rate"] is not None else "-"))
        groups = {}
        for e in es:
            tc = e.get("task_class") or "unscoped"
            groups.setdefault(tc, []).append(e)
        for tc in sorted(groups):
            sub = summarize(groups[tc])
            print("    %-14s n=%-3d avg_q=%s success=%s"
                  % (tc, sub["n"],
                     ("%.2f" % sub["avg_quality"]) if sub["avg_quality"] is not None else "-",
                     ("%.0f%%" % (100 * sub["success_rate"])) if sub["success_rate"] is not None else "-"))
    return 0


# ---------- silent post-job reviews ----------
#
# Hardcoded: every queue job that finishes with an answer is reviewed by a
# separate model in the background and the rating is recorded as feedback
# (evals.json) so dispatch learns from real outcomes. The review is silent: it
# creates no queue job, no inbox notification and never touches the job record.
# Preference: own hardware (on-device, then LAN) before hosted free models; when
# the judged job ran on this machine or the LAN (or was sensitive), the reviewer
# must be local/LAN too, so job text never leaves the machine/LAN for review.

AUTO_REVIEW_PROMPT_CHARS = 4000
AUTO_REVIEW_REPLY_CHARS = 4000
AUTO_REVIEW_MAX_OUTPUT_TOKENS = 160
AUTO_REVIEW_TIMEOUT = 300
_REVIEW_CLASS_RANK = {"strong": 2, "standard": 1, "lite": 0}
# Installed app home only: a checkout or a test copy never spawns background
# work (same rule as the LAN peer watcher).
_AUTO_REVIEW_HARDCODED = (
    not (os.environ.get("MODEL_ROUTER_HOME") or "").strip()
    and os.path.abspath(HOME_DIR) != os.path.abspath(SKILL_DIR))


def auto_review_enabled():
    """Reviews are on by default for the installed dispatcher home, but the
    user can disable them in Settings (COWCAT_AI_AUTO_REVIEW=0) or config.json
    ({"auto_review": false}). Tests/checkouts never spawn background work."""
    raw = os.environ.get("COWCAT_AI_AUTO_REVIEW", "").strip().lower()
    if raw in ("0", "false", "off", "no"):
        return False
    if raw in ("1", "true", "on", "yes"):
        return _AUTO_REVIEW_HARDCODED
    cfg = load_json(CONFIG_PATH, {})
    if isinstance(cfg, dict) and cfg.get("auto_review") is False:
        return False
    return _AUTO_REVIEW_HARDCODED


def _model_class_for(reg, provider, entry):
    server = None
    if provider == "llamaswap" and isinstance(entry, dict):
        server = _llamaswap_server_by_id(entry.get("server"))
    return model_class(provider, entry, server)


def auto_review_pick(reg, job, primary=None):
    """Choose a reviewer for a finished job: a free chat model that is not the
    judged model and not the primary conversation model. Self-hosted (on-device
    then LAN) beats hosted; a stronger class beats a weaker one; a different
    llama-swap server than the judged job's is preferred. When the judged job's
    text must stay local/LAN (sensitive or own-hardware job), only on-device and
    LAN models qualify. Returns (provider, entry) or (None, None)."""
    judged_raw = job.get("model") or ""
    judged = canonical_model(judged_raw)
    jprov, jentry = _registry_model(reg, judged_raw)
    jclass = _model_class_for(reg, jprov, jentry) if jentry else ""
    jserver = (jentry or {}).get("server") or ""
    stay_local = (bool(job.get("sensitive")) or sensitive_mode()
                  or jprov in ("lmstudio-local", "llamaswap")
                  or jclass in ("local", "lan"))
    if primary is None:
        primary = _primary_model_ident()
    runtime = load_runtime()
    blacklisted = blacklist_models(runtime)
    live_local = _live_local_models(reg)
    ranked = []
    for provider in ("lmstudio-local", "llamaswap", "lmstudio-cloud",
                     "gemini", "open-net", "copilot"):
        for m in (reg.get(provider) or {}).get("models") or []:
            if not isinstance(m, dict):
                continue
            if (m.get("kind") or "chat") != "chat":
                continue
            if (m.get("tier") or "free") != "free":
                continue
            ident = m.get("name") or m.get("id") or ""
            key = canonical_model(ident)
            if not key or key == judged \
                    or model_tail(key) == model_tail(judged):
                continue
            if primary and _is_primary(ident, primary):
                continue
            if _is_primary_llamaswap_server(provider, m, primary):
                continue
            if provider == "open-net" and not open_net_selectable(reg, m):
                continue
            if provider == "llamaswap" and not llamaswap_selectable(reg, m):
                continue
            if key in blacklisted or circuit_open(ident):
                continue
            if provider == "lmstudio-local" and not _local_model_live(m, live_local):
                continue
            if stay_local and not _sensitive_allows(provider, m):
                continue
            kclass = _model_class_for(reg, provider, m)
            if provider == "llamaswap":
                own = 0 if kclass == "lan" else 1
            elif provider == "lmstudio-local":
                own = 0 if (m.get("privacy") or "") == "local" else 1
            else:
                own = 2
            rank = _REVIEW_CLASS_RANK.get(m.get("capability_class") or "standard", 1)
            other_server = 1 if (jserver and (m.get("server") or "") == jserver) else 0
            ranked.append(((own, -rank, other_server, key), provider, m))
    if not ranked:
        return None, None
    ranked.sort(key=lambda row: row[0])
    return ranked[0][1], ranked[0][2]


def _job_prompt_text(job):
    """Best-effort original request text for the reviewer."""
    path = job.get("prompt_file")
    if path:
        try:
            with open(path, encoding="utf-8") as f:
                return f.read(AUTO_REVIEW_PROMPT_CHARS + 1)
        except OSError:
            pass
    path = job.get("body_file")
    if path:
        try:
            with open(path, encoding="utf-8") as f:
                body = json.load(f)
            msgs = body.get("messages") if isinstance(body, dict) else None
            if isinstance(msgs, list):
                parts = []
                for m in msgs[-4:]:
                    if isinstance(m, dict) and isinstance(m.get("content"), str):
                        parts.append(m["content"])
                return "\n".join(parts)[:AUTO_REVIEW_PROMPT_CHARS + 1]
        except (OSError, ValueError):
            pass
    return ""


def auto_review_prompt(prompt_text, reply):
    """The reviewer's instruction: grade the answer against the task 1-5."""
    task = (prompt_text or "").strip()
    answer = (reply or "").strip()
    if len(task) > AUTO_REVIEW_PROMPT_CHARS:
        task = task[:AUTO_REVIEW_PROMPT_CHARS] + "\n[...truncated]"
    if len(answer) > AUTO_REVIEW_REPLY_CHARS:
        answer = answer[:AUTO_REVIEW_REPLY_CHARS] + "\n[...truncated]"
    return (
        "You are grading another model's answer. Rate the ANSWER for the TASK "
        "on an integer scale 1-5 (5 = correct, complete and directly useful; "
        "3 = partially useful; 1 = wrong or useless). Reply with ONLY one JSON "
        "object: {\"quality\": N, \"reason\": \"one short sentence\"}\n\n"
        "TASK:\n" + task + "\n\nANSWER:\n" + answer + "\n")


def parse_review_rating(text):
    """(quality, reason) from the reviewer's reply; None when unreadable."""
    if not isinstance(text, str):
        return None
    raw = text.strip()
    if not raw:
        return None
    candidates = [raw]
    fence = re.search(r"```(?:json)?\s*(.*?)```", raw, re.S | re.I)
    if fence:
        candidates.insert(0, fence.group(1).strip())
    brace = re.search(r"\{[^{}]*\}", raw, re.S)
    if brace:
        candidates.append(brace.group(0))
    for cand in candidates:
        try:
            obj = json.loads(cand)
        except (ValueError, TypeError):
            continue
        if isinstance(obj, dict):
            q = obj.get("quality")
            if isinstance(q, str) and q.strip().isdigit():
                q = int(q.strip())
            if isinstance(q, int) and not isinstance(q, bool) and 1 <= q <= 5:
                reason = obj.get("reason")
                return q, (reason.strip()[:240] if isinstance(reason, str) else "")
    m = re.search(r"(?:quality|rating|score)\D{0,12}([1-5])(?!\d)", raw, re.I)
    if m:
        return int(m.group(1)), ""
    return None


def record_auto_review(job, reviewer_model, quality, reason=""):
    """Append one review to evals.json (the feedback store dispatch scores
    from). Idempotent per job: an auto review is recorded at most once."""
    job_id = job.get("id") or ""
    model = canonical_model(job.get("model") or "")
    if not job_id or not model:
        return False
    if not isinstance(quality, int) or isinstance(quality, bool) \
            or not 1 <= quality <= 5:
        return False
    ws = job.get("workspace") or workspace_label()
    reviewer = canonical_model(reviewer_model or "")
    note = "auto-review by %s" % reviewer
    if reason:
        note += ": " + reason
    entry = {"ts": now_iso(), "task_id": job_id, "model": model, "ws": ws,
             "success": True, "quality": quality,
             "task_class": job_task_class(job), "note": note[:400],
             "source": "auto", "reviewer": reviewer}
    with state_lock():
        evals = load_json(EVALS_PATH, [])
        if not isinstance(evals, list):
            evals = []
        if any(isinstance(e, dict) and e.get("task_id") == job_id
               and e.get("source") == "auto" for e in evals):
            return False
        evals.append(entry)
        save_json(EVALS_PATH, evals[-2000:])
    return True


def _auto_review_invoke(provider, model, prompt, workspace, sensitive,
                        max_output_tokens=None, timeout=None):
    """One bounded reviewer call in a child process (quota, gates and usage
    accounting still apply). Returns the reply text or None."""
    fd, path = tempfile.mkstemp(prefix="auto_review_", suffix=".prompt")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(prompt)
        sub = "call" if provider == "gemini" else "openai-call"
        cmd = [sys.executable, "-B", os.path.abspath(__file__), sub,
               "--model", model, "--prompt-file", path, "--json",
               "--workspace", workspace,
               "--max-output-tokens",
               str(max_output_tokens or AUTO_REVIEW_MAX_OUTPUT_TOKENS)]
        try:
            proc = subprocess.run(
                cmd, capture_output=True, text=True,
                env=worker_env(workspace=workspace, sensitive=sensitive),
                timeout=timeout or AUTO_REVIEW_TIMEOUT)
        except (OSError, subprocess.SubprocessError):
            return None
        if proc.returncode != 0:
            return None
        try:
            payload = json.loads(proc.stdout or "")
        except ValueError:
            return None
        reply = payload.get("reply") if isinstance(payload, dict) else None
        return reply if isinstance(reply, str) else None
    finally:
        try:
            os.remove(path)
        except OSError:
            pass


def auto_review_job(job_id, invoke=None):
    """Review one finished job silently: grade its reply with a separate model
    and record the rating in evals.json. Never touches the job record, the
    queue or the inbox, and prints nothing."""
    job = queue_load(job_id)
    if not isinstance(job, dict) or job.get("status") != "succeeded":
        return False
    result = job.get("result")
    reply = result.get("reply") if isinstance(result, dict) else None
    if not isinstance(reply, str) or not reply.strip():
        return False
    try:
        existing = load_json(EVALS_PATH, [])
    except Exception:  # noqa: BLE001 - corrupt evals is fail-closed
        existing = []
    for e in existing if isinstance(existing, list) else []:
        if isinstance(e, dict) and e.get("task_id") == job_id \
                and e.get("source") == "auto":
            return False
    try:
        reg = load_registry_strict()
    except SystemExit:
        return False
    provider, entry = auto_review_pick(reg, job)
    if not entry:
        return False
    reviewer = entry.get("name") or entry.get("id") or ""
    prompt = auto_review_prompt(_job_prompt_text(job), reply)
    ws = job.get("workspace") or workspace_label()
    sensitive = bool(job.get("sensitive")) or sensitive_mode()
    if invoke is None:
        text = _auto_review_invoke(provider, reviewer, prompt, ws, sensitive)
    else:
        text = invoke(provider, reviewer, prompt, ws, sensitive)
    parsed = parse_review_rating(text)
    if not parsed:
        return False
    return record_auto_review(job, reviewer, parsed[0], parsed[1])


AUTO_REVIEW_MAX_CONCURRENT = max(1, int(os.environ.get("COWCAT_AI_AUTO_REVIEW_MAX", "2")))
_AUTO_REVIEW_SLOT_DIR = os.path.join(STATE_DIR, "auto_review_slots")
_AUTO_REVIEW_SLOT_ENV = "COWCAT_AI_AUTO_REVIEW_SLOT"


def _review_slot_is_ours(path, slot_dir):
    """True only for a slot file inside the given slot directory.

    The slot path travels to the reviewer through the environment, so it must be
    validated before it is unlinked: otherwise `COWCAT_AI_AUTO_REVIEW_SLOT=/any
    /file router.py auto-review` deletes that file."""
    try:
        real = os.path.realpath(path)
        base = os.path.realpath(slot_dir)
        return (os.path.dirname(real) == base
                and os.path.basename(real).startswith("slot-"))
    except OSError:
        return False


def _auto_review_slot_is_ours(path):
    return _review_slot_is_ours(path, _AUTO_REVIEW_SLOT_DIR)


def _pid_alive(pid):
    try:
        value = int(pid)
    except (TypeError, ValueError):
        return False
    if value <= 1 or value >= (1 << 31):
        return False        # 0/-1 would address a process group, not a process
    try:
        os.kill(value, 0)
        return True
    except OSError:
        return False


def _review_slot_acquire(slot_dir, max_concurrent):
    """Reserve one of `max_concurrent` review slots in `slot_dir`, or None.

    One detached reviewer per finished job is unbounded fan-out: a burst of
    successes used to spawn a reviewer each, every one making its own model
    call, silently. Slots are exclusive files holding the reviewer's pid, so the
    bound holds across worker processes and stale slots (crashed reviewers) are
    reclaimed. The reviewer deletes its own slot when it exits."""
    try:
        os.makedirs(slot_dir, mode=0o700, exist_ok=True)
        os.chmod(slot_dir, 0o700)
    except OSError:
        return None
    for i in range(max(1, max_concurrent)):
        path = os.path.join(slot_dir, "slot-%d" % i)
        for attempt in (0, 1):
            try:
                fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                return {"path": path, "fd": fd, "pid": None}
            except FileExistsError:
                try:
                    with open(path, encoding="utf-8") as f:
                        holder = int(f.read().strip() or "0")
                except (OSError, ValueError):
                    holder = 0
                if holder and _pid_alive(holder):
                    break          # slot genuinely busy, try the next one
                try:
                    os.remove(path)  # stale slot from a dead reviewer
                except OSError:
                    break
                if attempt:
                    break
            except OSError:
                break
    return None


def _auto_review_slot():
    return _review_slot_acquire(_AUTO_REVIEW_SLOT_DIR, AUTO_REVIEW_MAX_CONCURRENT)


def _auto_review_slot_set_pid(slot, pid):
    try:
        slot["pid"] = int(pid)
        os.write(slot["fd"], str(int(pid)).encode())
        os.close(slot["fd"])
        slot["fd"] = None
    except (OSError, TypeError, ValueError):
        _auto_review_slot_release(slot)


def _auto_review_slot_release(slot):
    if not slot:
        return
    try:
        if slot.get("fd") is not None:
            os.close(slot["fd"])
    except OSError:
        pass
    try:
        os.remove(slot["path"])
    except OSError:
        pass


def _auto_review_launch(job_id, env=None, spawn=None):
    """Spawn the detached reviewer for a succeeded queue job. Silent: no
    queue entry, no inbox notification, no output. Never raises."""
    if not auto_review_enabled():
        return False
    slot = _auto_review_slot()
    if slot is None:
        return False  # saturated: skip this review instead of fanning out
    try:
        cmd = [sys.executable, "-B", os.path.abspath(__file__),
               "auto-review", "--id", job_id]
        child_env = dict(env if env is not None else os.environ)
        child_env[_AUTO_REVIEW_SLOT_ENV] = slot["path"]
        if spawn is not None:
            spawn(cmd, child_env)
            _auto_review_slot_set_pid(slot, os.getpid())
        else:
            proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL,
                                    start_new_session=True, close_fds=True,
                                    env=child_env)
            # The reviewer owns the slot from here: it removes the file on exit.
            _auto_review_slot_set_pid(slot, proc.pid)
        return True
    except Exception:  # noqa: BLE001 - review must never break a job
        _auto_review_slot_release(slot)
        return False


def cmd_auto_review(args):
    # Detached internal command: silent by contract (never prints to a user
    # surface); exit 0 whether or not a review was recorded.
    slot_path = os.environ.get(_AUTO_REVIEW_SLOT_ENV)
    try:
        auto_review_job(args.id)
    except Exception:  # noqa: BLE001
        pass
    finally:
        if slot_path and _auto_review_slot_is_ours(slot_path):
            try:
                os.remove(slot_path)  # release the launch slot for the next job
            except OSError:
                pass
    return 0


# ---------- interaction review (learned instructions) ----------
#
# Each completed chat turn appends a compact, bounded record (request, outcome,
# errors, model) to state/interactions.jsonl. In the background a separate free
# model reviews pending records and maintains a small list of learned
# instructions in state/learned_instructions.json. The app injects those
# instructions into every agent turn (AgentContext), so a correction or a
# recurring failure sticks across sessions. Silent and bounded: no queue job, no
# inbox notice, no transcripts; sensitive records only ever go to a local/LAN
# reviewer (auto_review_pick enforces that from the record's sensitive flag).

INTERACTIONS_PATH = os.path.join(STATE_DIR, "interactions.jsonl")
LEARNED_INSTRUCTIONS_PATH = os.path.join(STATE_DIR, "learned_instructions.json")
INTERACTION_REVIEW_STATE_PATH = os.path.join(STATE_DIR, "interaction_review.json")
INTERACTION_MAX_RECORDS = 200
INTERACTION_BATCH = 20
INTERACTION_TEXT_CHARS = 400
INTERACTION_REVIEW_MAX_OUTPUT_TOKENS = 400
INTERACTION_REVIEW_TIMEOUT = 300
INTERACTION_REVIEW_MIN_INTERVAL = 120.0
INTERACTION_REVIEW_MAX_CONCURRENT = 1
LEARNED_MAX_INSTRUCTIONS = 30
LEARNED_MAX_CHARS = 280
LEARNED_MAX_BYTES = 8000
LEARNED_VERSION = 1
_INTERACTION_REVIEW_SLOT_DIR = os.path.join(STATE_DIR, "interaction_review_slots")
_INTERACTION_REVIEW_SLOT_ENV = "COWCAT_AI_INTERACTION_REVIEW_SLOT"

_SECRET_PATTERNS = (
    re.compile(r"\bsk-[A-Za-z0-9_-]{12,}\b"),
    re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}\b"),
    re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}"),
    re.compile(r"(?i)\b(?:api[_-]?key|access[_-]?token|secret|password)"
               r"\s*[:=]\s*\S+"),
)
_EMAIL_RE = re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.-]+\b")


def interaction_review_enabled():
    """Background interaction review shares the auto-review switch; it can be
    disabled on its own with COWCAT_AI_INTERACTION_REVIEW=0. Installed app home
    only - checkouts and tests never spawn background work."""
    raw = os.environ.get("COWCAT_AI_INTERACTION_REVIEW", "").strip().lower()
    if raw in ("0", "false", "off", "no"):
        return False
    if raw in ("1", "true", "on", "yes"):
        return _AUTO_REVIEW_HARDCODED
    return auto_review_enabled()


def _compact_interaction_text(value, limit=INTERACTION_TEXT_CHARS):
    if not isinstance(value, str):
        return ""
    text = " ".join(value.split())
    for pat in _SECRET_PATTERNS:
        text = pat.sub("[redacted]", text)
    text = _EMAIL_RE.sub("[email]", text)
    if len(text) > limit:
        text = text[:limit] + "\u2026"
    return text


def sanitize_interaction(raw):
    """Validate and bound one app-supplied interaction record, or None."""
    if not isinstance(raw, dict):
        return None
    rec = {
        "id": _compact_interaction_text(raw.get("id"), 64)
        or "i" + secrets.token_hex(6),
        "ts": _compact_interaction_text(raw.get("ts") or now_iso(), 40),
        "workspace": _compact_interaction_text(
            raw.get("workspace") or workspace_label(), 80),
        "session": _compact_interaction_text(raw.get("session"), 64),
        "provider": _compact_interaction_text(raw.get("provider"), 40),
        "model": canonical_model(
            _compact_interaction_text(raw.get("model"), 120)),
        "status": _compact_interaction_text(raw.get("status") or "ok", 40),
        "request": _compact_interaction_text(raw.get("request")),
        "outcome": _compact_interaction_text(raw.get("outcome")),
        "error": _compact_interaction_text(raw.get("error")),
        "tool_errors": [],
        "sensitive": bool(raw.get("sensitive")) or sensitive_mode(),
    }
    tool_errors = raw.get("tool_errors")
    if isinstance(tool_errors, list):
        for item in tool_errors[:3]:
            cleaned = _compact_interaction_text(item, 200)
            if cleaned:
                rec["tool_errors"].append(cleaned)
    if not (rec["request"] or rec["outcome"] or rec["error"]
            or rec["tool_errors"]):
        return None
    return rec


def load_interactions():
    rows = []
    try:
        with open(INTERACTIONS_PATH, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    rec = json.loads(line)
                except ValueError:
                    continue
                if isinstance(rec, dict) and rec.get("id"):
                    rows.append(rec)
    except OSError:
        pass
    return rows


def record_interaction(raw):
    """Append one compact interaction record to the bounded local log."""
    rec = sanitize_interaction(raw)
    if rec is None:
        return None
    with state_lock():
        rows = [r for r in load_interactions() if r.get("id") != rec["id"]]
        rows.append(rec)
        rows = rows[-INTERACTION_MAX_RECORDS:]
        os.makedirs(STATE_DIR, exist_ok=True)
        tmp = "%s.%d.tmp" % (INTERACTIONS_PATH, os.getpid())
        fd = os.open(tmp, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            try:
                os.fchmod(f.fileno(), 0o600)
            except OSError:
                pass
            for row in rows:
                f.write(json.dumps(row, separators=(",", ":")) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, INTERACTIONS_PATH)
        try:
            dir_fd = os.open(os.path.dirname(INTERACTIONS_PATH) or ".",
                             os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
    return rec


def _clean_instruction_text(value):
    if not isinstance(value, str):
        return ""
    text = " ".join(value.split()).strip()
    if not text:
        return ""
    if any(pat.search(text) for pat in _SECRET_PATTERNS) or _EMAIL_RE.search(text):
        return ""  # never learn secrets or PII as a standing instruction
    if len(text) > LEARNED_MAX_CHARS:
        text = text[:LEARNED_MAX_CHARS - 1].rstrip() + "\u2026"
    return text


def load_learned_instructions():
    """Read the bounded learned-instruction store (never raises)."""
    raw = load_json(LEARNED_INSTRUCTIONS_PATH, {})
    if not isinstance(raw, dict):
        raw = {}
    out = {"version": LEARNED_VERSION,
           "updated": str(raw.get("updated") or "")[:40],
           "instructions": [], "reviewed": []}
    seen = set()
    raw_instructions = raw.get("instructions")
    for item in raw_instructions if isinstance(raw_instructions, list) else []:
        if not isinstance(item, dict):
            continue
        text = _clean_instruction_text(item.get("text"))
        key = text.lower()
        if not text or key in seen:
            continue
        seen.add(key)
        ident = str(item.get("id") or "").strip()[:24] \
            or ("k" + secrets.token_hex(4))
        created = str(item.get("created") or now_iso())[:40]
        out["instructions"].append({
            "id": ident, "text": text, "created": created,
            "updated": str(item.get("updated") or created)[:40],
        })
    out["instructions"] = out["instructions"][-LEARNED_MAX_INSTRUCTIONS:]
    raw_reviewed = raw.get("reviewed")
    for rid in raw_reviewed if isinstance(raw_reviewed, list) else []:
        if isinstance(rid, str) and rid and rid not in out["reviewed"]:
            out["reviewed"].append(rid)
    out["reviewed"] = out["reviewed"][-INTERACTION_MAX_RECORDS:]
    return out


def save_learned_instructions(data):
    """Write the learned-instruction store, enforcing count and byte caps."""
    data = dict(data or {})
    instructions = []
    seen = set()
    raw_instructions = data.get("instructions")
    for item in raw_instructions if isinstance(raw_instructions, list) else []:
        if not isinstance(item, dict):
            continue
        text = _clean_instruction_text(item.get("text"))
        if not text or text.lower() in seen:
            continue
        seen.add(text.lower())
        created = str(item.get("created") or now_iso())[:40]
        instructions.append({
            "id": str(item.get("id") or "").strip()[:24]
            or ("k" + secrets.token_hex(4)),
            "text": text, "created": created,
            "updated": str(item.get("updated") or created)[:40],
        })
    data = {"version": LEARNED_VERSION, "updated": now_iso(),
            "instructions": instructions[-LEARNED_MAX_INSTRUCTIONS:],
            "reviewed": [r for r in data.get("reviewed") or []
                         if isinstance(r, str) and r][
                             -INTERACTION_MAX_RECORDS:]}
    while len(data["instructions"]) > 1:
        encoded = json.dumps(data, ensure_ascii=False).encode("utf-8")
        if len(encoded) <= LEARNED_MAX_BYTES:
            break
        data["instructions"].pop(0)
    with state_lock():
        save_json(LEARNED_INSTRUCTIONS_PATH, data)
    return data


def parse_interaction_review(text):
    """Validated reviewer delta: {"add", "update", "remove"} or None."""
    if not isinstance(text, str):
        return None
    raw = text.strip()
    if not raw:
        return None
    candidates = [raw]
    fence = re.search(r"```(?:json)?\s*(.*?)```", raw, re.S | re.I)
    if fence:
        candidates.insert(0, fence.group(1).strip())
    brace = re.search(r"\{.*\}", raw, re.S)
    if brace:
        candidates.append(brace.group(0))
    for cand in candidates:
        try:
            obj = json.loads(cand)
        except (ValueError, TypeError):
            continue
        if not isinstance(obj, dict):
            continue
        if not any(k in obj for k in ("add", "update", "remove")):
            continue
        add = obj.get("add") or []
        upd = obj.get("update") or []
        rem = obj.get("remove") or []
        if not all(isinstance(v, list) for v in (add, upd, rem)):
            continue
        return {"add": add, "update": upd, "remove": rem}
    return None


def apply_learned_instructions(data, update):
    """Apply a validated delta to the store. Returns (data, counts)."""
    rows = [dict(i) for i in (data.get("instructions") or [])
            if isinstance(i, dict) and i.get("id")]
    counts = {"add": 0, "update": 0, "remove": 0}
    if not isinstance(update, dict):
        return data, counts
    by_id = {i["id"]: i for i in rows}
    removed = set()
    for rid in update.get("remove") or []:
        if isinstance(rid, str) and rid in by_id:
            removed.add(rid)
    rows = [r for r in rows if r["id"] not in removed]
    counts["remove"] = len(removed)
    for item in update.get("update") or []:
        if not isinstance(item, dict):
            continue
        rid = str(item.get("id") or "")
        text = _clean_instruction_text(item.get("text"))
        if rid in by_id and rid not in removed and text \
                and by_id[rid]["text"].lower() != text.lower():
            by_id[rid]["text"] = text
            by_id[rid]["updated"] = now_iso()
            counts["update"] += 1
    existing = {r["text"].lower() for r in rows}
    for item in update.get("add") or []:
        raw_text = item if isinstance(item, str) \
            else item.get("text") if isinstance(item, dict) else ""
        text = _clean_instruction_text(raw_text)
        if not text or text.lower() in existing:
            continue
        rows.append({"id": "k" + secrets.token_hex(4), "text": text,
                     "created": now_iso(), "updated": now_iso()})
        existing.add(text.lower())
        counts["add"] += 1
    data = dict(data or {})
    data["instructions"] = rows[-LEARNED_MAX_INSTRUCTIONS:]
    return data, counts


def interaction_review_prompt(instructions, interactions):
    """Compact reviewer prompt: current rules plus recent bounded records."""
    current = instructions.get("instructions") or []
    lines = [
        "You maintain durable behavior instructions for an AI coding assistant.",
        "Review RECENT INTERACTIONS (request, outcome, errors). Reply with ONLY "
        "one JSON object: {\"add\": [\"...\"], \"update\": "
        "[{\"id\": \"...\", \"text\": \"...\"}], \"remove\": [\"...\"]}.",
        "Rules: add or update a rule ONLY when it would prevent a recurring "
        "failure or a user correction. Each rule <= %d chars, general, testable, "
        "no secrets, names, emails, transcript quotes or paths. No duplicate of "
        "an existing rule - update it instead. Return empty arrays when nothing "
        "new was learned." % LEARNED_MAX_CHARS,
        "",
        "CURRENT INSTRUCTIONS:",
    ]
    if current:
        for item in current:
            lines.append("- [%s] %s" % (item.get("id"), item.get("text")))
    else:
        lines.append("(none)")
    lines += ["", "RECENT INTERACTIONS:"]
    shown = 0
    budget = 6000
    used = sum(len(line) + 1 for line in lines)
    for rec in interactions:
        parts = ["[%s]" % rec.get("id", ""),
                 "model=%s" % (rec.get("model") or "?"),
                 "status=%s" % (rec.get("status") or "ok")]
        if rec.get("request"):
            parts.append("request=%r" % rec["request"])
        if rec.get("error"):
            parts.append("error=%r" % rec["error"])
        if rec.get("tool_errors"):
            parts.append("tool_errors=%r" % rec["tool_errors"])
        if rec.get("outcome"):
            parts.append("outcome=%r" % rec["outcome"])
        line = "- " + " ".join(parts)
        if len(line) > 500:
            line = line[:500] + "\u2026"
        if shown and used + len(line) + 1 > budget:
            break
        lines.append(line)
        used += len(line) + 1
        shown += 1
    lines += ["", "Return only the JSON object."]
    return "\n".join(lines)


def _interaction_review_pick(reg, records):
    """(provider, entry), sensitive for the reviewer, using auto-review's
    picker so own-hardware preference and local-only sensitive rules apply."""
    last_model = ""
    for rec in reversed(records):
        if rec.get("model"):
            last_model = rec["model"]
            break
    sensitive = sensitive_mode() or any(r.get("sensitive") for r in records)
    provider, entry = auto_review_pick(
        reg, {"model": last_model, "sensitive": sensitive})
    return (provider, entry), sensitive


def interaction_review_job(force=False, invoke=None):
    """Review pending interactions into learned instructions. Never raises for
    reviewer/parse failures; returns a small summary dict."""
    data = load_learned_instructions()
    reviewed = set(data.get("reviewed") or [])
    pending = [r for r in load_interactions() if r.get("id") not in reviewed]
    pending = pending[:INTERACTION_BATCH]
    if not pending:
        return {"reviewed": 0, "skipped": "empty"}
    try:
        reg = load_registry_strict()
    except SystemExit:
        return {"reviewed": 0, "skipped": "registry"}
    (provider, entry), sensitive = _interaction_review_pick(reg, pending)
    if not entry:
        return {"reviewed": 0, "skipped": "no_reviewer"}
    reviewer = entry.get("name") or entry.get("id") or ""
    prompt = interaction_review_prompt(data, pending)
    ws = pending[-1].get("workspace") or workspace_label()
    if invoke is None:
        text = _auto_review_invoke(
            provider, reviewer, prompt, ws, sensitive,
            max_output_tokens=INTERACTION_REVIEW_MAX_OUTPUT_TOKENS,
            timeout=INTERACTION_REVIEW_TIMEOUT)
    else:
        text = invoke(provider, reviewer, prompt, ws, sensitive)
    update = parse_interaction_review(text)
    if update is None:
        return {"reviewed": 0, "skipped": "unparsed"}
    data, counts = apply_learned_instructions(data, update)
    ids = [r["id"] for r in pending]
    seen = list(data.get("reviewed") or [])
    for rid in ids:
        if rid not in seen:
            seen.append(rid)
    data["reviewed"] = seen[-INTERACTION_MAX_RECORDS:]
    save_learned_instructions(data)
    return {"reviewed": len(ids), "reviewer": canonical_model(reviewer),
            "add": counts["add"], "update": counts["update"],
            "remove": counts["remove"]}


def interaction_review_due(now=None, force=False):
    if force:
        return True
    now = time.time() if now is None else now
    # Cheap interval check first: every completed turn calls this, so the
    # common not-due path must not scan the interaction log.
    last = _interaction_review_last_launch()
    if last > 0 and (now - last) < INTERACTION_REVIEW_MIN_INTERVAL:
        return False
    reviewed = set(load_learned_instructions().get("reviewed") or [])
    return any(r.get("id") not in reviewed for r in load_interactions())


def _interaction_review_last_launch():
    raw = load_json(INTERACTION_REVIEW_STATE_PATH, {})
    if isinstance(raw, dict):
        try:
            return float(raw.get("last_launch") or 0.0)
        except (TypeError, ValueError):
            return 0.0
    return 0.0


def _mark_interaction_review_launched(timestamp=None):
    with state_lock():
        save_json(INTERACTION_REVIEW_STATE_PATH,
                  {"last_launch": timestamp if timestamp is not None
                   else time.time()})


def _interaction_review_launch(env=None, spawn=None, force=False):
    """Spawn the detached interaction reviewer when due. Silent: no queue
    entry, no inbox notification, no output. Never raises."""
    if not interaction_review_enabled():
        return False
    if not interaction_review_due(force=force):
        return False
    slot = _review_slot_acquire(_INTERACTION_REVIEW_SLOT_DIR,
                                INTERACTION_REVIEW_MAX_CONCURRENT)
    if slot is None:
        return False
    try:
        try:
            _mark_interaction_review_launched()
        except OSError:
            pass
        cmd = [sys.executable, "-B", os.path.abspath(__file__),
               "interaction-review"]
        child_env = dict(env if env is not None else os.environ)
        child_env[_INTERACTION_REVIEW_SLOT_ENV] = slot["path"]
        if spawn is not None:
            spawn(cmd, child_env)
            _auto_review_slot_set_pid(slot, os.getpid())
        else:
            proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL,
                                    start_new_session=True, close_fds=True,
                                    env=child_env)
            _auto_review_slot_set_pid(slot, proc.pid)
        return True
    except Exception:  # noqa: BLE001 - review must never break a turn
        _auto_review_slot_release(slot)
        return False


_INTERACTION_REVIEW_CHECK_AT = {"at": 0.0}
INTERACTION_REVIEW_CHECK_SECONDS = 30.0


def schedule_interaction_review_if_due():
    """Idle-runner hook: launch a bounded interaction review when due. The
    check itself is throttled so the idle loop does not re-read state every
    tick."""
    now = time.time()
    if now - _INTERACTION_REVIEW_CHECK_AT["at"] < INTERACTION_REVIEW_CHECK_SECONDS:
        return False
    _INTERACTION_REVIEW_CHECK_AT["at"] = now
    return _interaction_review_launch()


def cmd_record_interaction(args):
    raw_text = getattr(args, "data", None)
    if raw_text is None:
        raw_text = sys.stdin.read(65536) if not sys.stdin.isatty() else ""
    try:
        raw = json.loads(raw_text or "")
    except ValueError:
        fail(EXIT_FAIL, "bad_json",
             "record-interaction expects a JSON object on stdin or --data")
    rec = record_interaction(raw)
    if rec is None:
        fail(EXIT_FAIL, "bad_record", "interaction record had no usable fields")
    launched = False
    try:
        launched = _interaction_review_launch()
    except Exception:  # noqa: BLE001
        launched = False
    if getattr(args, "json", False):
        print(json.dumps({"recorded": True, "id": rec["id"],
                          "review_launched": launched}, indent=2))
    return 0


def cmd_interaction_review(args):
    # Detached internal command: silent by default (never prints to a user
    # surface); exit 0 whether or not anything was learned.
    slot_path = os.environ.get(_INTERACTION_REVIEW_SLOT_ENV)
    force = bool(getattr(args, "force", False))
    try:
        if not force and not interaction_review_enabled():
            # Checkouts/tests and disabled settings never call a model, even
            # when the command is invoked directly; --force is the manual
            # override.
            summary = {"reviewed": 0, "skipped": "disabled"}
        elif getattr(args, "if_due", False) and not force \
                and not interaction_review_due():
            summary = {"reviewed": 0, "skipped": "not_due"}
        else:
            summary = interaction_review_job(force=force)
    except Exception:  # noqa: BLE001
        summary = {"reviewed": 0, "skipped": "error"}
    finally:
        if slot_path and _review_slot_is_ours(
                slot_path, _INTERACTION_REVIEW_SLOT_DIR):
            try:
                os.remove(slot_path)
            except OSError:
                pass
    if getattr(args, "json", False):
        print(json.dumps(summary, indent=2))
    return 0


# ---------- commands: maintenance ----------

PROBE_CACHE_PATH = os.path.join(STATE_DIR, "gemini_probe.json")

# Models that are callable but not chat/completion models: they must never be
# merged into the routing registry, whose entries assume text-in/text-out.
REGISTRY_EXCLUDE_HINTS = (
    "tts", "transcribe", "embedding", "image", "veo", "lyria", "omni",
    "live", "robotics", "computer-use", "deep-research", "antigravity",
    "nano-banana")


def _registry_eligible(name):
    low = name.lower()
    return not any(h in low for h in REGISTRY_EXCLUDE_HINTS)


def _guess_family(name):
    low = name.lower()
    if "gemma" in low:
        return "gemma4-api"
    if "pro" in low:
        return "gemini-pro"
    if "lite" in low:
        return "gemini-flash-lite"
    return "gemini-flash"


def _default_registry_entry(m, tier="free"):
    """Registry entry for a newly discovered model, matching the curated schema."""
    name = m["name"]
    fam = _guess_family(name)
    lite = fam == "gemini-flash-lite"
    cap_in = m.get("inputTokenLimit")
    cap_out = m.get("outputTokenLimit")
    return {
        "name": name,
        "tier": tier,
        "family": fam,
        "in": cap_in,
        "out": cap_out,
        "context": cap_in,
        # Gemini API serves function calling for flash-lite and Gemma too;
        # the old `fam != "gemini-flash-lite"` default wrongly rejected them
        # whenever a caller used dispatch --needs tools.
        "capabilities": {"text": True, "vision": True,
                         "tools": True, "json": True, "stream": True},
        "speed": "fast" if lite else "balanced",
        "strengths": (["chat", "summarization", "extraction", "polling"]
                      if lite else ["chat", "code", "reasoning"]),
        "privacy": "hosted",
        "max_concurrency": 2,
        "capability_class": ("strong" if fam == "gemini-pro"
                             else "lite" if lite else "standard"),
        "note": "auto-discovered %s" % pacific_today(),
    }


def _fetch_all_models(key):
    models, token = [], None
    while True:
        url = API_BASE + "?pageSize=1000" + (
            "&pageToken=" + urllib.parse.quote(token) if token else "")
        req = urllib.request.Request(url, headers={"x-goog-api-key": key})
        with _http_open(req, 30) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        models += data.get("models", [])
        token = data.get("nextPageToken")
        if not token:
            return models


def _probe_http(url, key, cfg, timeout):
    body = {"contents": [{"parts": [{"text": "hi"}]}],
            "generationConfig": cfg}
    req = urllib.request.Request(
        url, data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json", "x-goog-api-key": key})
    with _http_open(req, timeout) as resp:
        resp.read()


def _generate_content_url(name):
    """API_BASE already ends in /models, so accept both 'models/x' and 'x'."""
    bare = name[len("models/"):] if name.startswith("models/") else name
    return "%s/%s:generateContent" % (API_BASE, urllib.parse.quote(bare))


def _probe_gemini_model(name, key, timeout=20):
    """One minimal live call; classifies access without spending real tokens.

    Some models reject a zero thinking budget or a tiny output cap with a
    generic 400, so a failure walks a small ladder of configs before it is
    reported: thinking-less, then a slightly larger budget."""
    url = _generate_content_url(name)
    configs = ({"maxOutputTokens": 8, "thinkingConfig": {"thinkingBudget": 0}},
               {"maxOutputTokens": 8},
               {"maxOutputTokens": 32})
    last = None
    transient = False
    for cfg in configs:
        try:
            _probe_http(url, key, cfg, timeout)
            return {"status": 200, "kind": "ok",
                    "detail": "" if cfg is configs[0] else "fallback config"}
        except urllib.error.HTTPError as e:
            detail = ""
            try:
                detail = (json.loads(e.read().decode("utf-8", "replace"))
                          .get("error") or {}).get("message", "")[:200]
            except (ValueError, AttributeError):
                pass
            last = (e.code, detail)
            if e.code != 400:
                break
        except Exception as e:  # noqa: BLE001 - socket timeouts, TLS, etc.
            msg = str(e)[:120]
            low = msg.lower()
            transient = (isinstance(e, TimeoutError)
                         or isinstance(e, urllib.error.URLError)
                         or "timed out" in low or "timeout" in low
                         or "temporarily unavailable" in low)
            last = (-1, msg)
            break
    code, detail = last or (-1, "no attempt")
    # 5xx means "try again later", never "you cannot use this model"; a socket
    # timeout likewise says nothing about access. Both used to land in the
    # catch-all "error" bucket, which made a slow or busy afternoon look like
    # a catalog of broken models.
    kind = {429: "quota", 404: "not_found", 500: "busy", 502: "busy",
            503: "busy", 504: "busy"}.get(
        code, "modality" if code == 400 else "error")
    if code == -1 and transient:
        kind = "timeout"
    return {"status": code, "kind": kind, "detail": detail}


def _assist_candidates(reg, probes, hint, extra=()):
    """Ordered models able to classify new entries: explicit id, else working
    free flash models (newest first), including ones discovered this run."""
    if hint and hint != "auto":
        return [hint if hint.startswith("models/") else "models/" + hint]

    def usable(name):
        return probes.get(name, {}).get("kind") in (None, "ok")

    def flash_non_lite(name):
        return "flash" in name and "lite" not in name

    blacklisted = blacklist_models()
    cands = [m.get("name", "") for m in (reg.get("gemini") or {}).get("models", [])
             if m.get("tier") == "free" and flash_non_lite(m.get("name", ""))
             and usable(m.get("name", ""))
             and canonical_model(m.get("name", "")) not in blacklisted]
    fresh = [m["name"] for m in extra
             if _registry_eligible(m["name"]) and usable(m["name"])
             and flash_non_lite(m["name"])]
    ordered = sorted(set(cands) | set(fresh), reverse=True)
    if ordered:
        return ordered
    any_ok = sorted((m["name"] for m in extra if usable(m["name"])), reverse=True)
    return any_ok or ["models/gemini-flash-latest"]


def _pick_assist_model(reg, probes, hint, extra=()):
    return _assist_candidates(reg, probes, hint, extra)[0]


def _assist_registry_entries(added, reg, probes, hint, key, extra=()):
    """Ask a working model to classify newly added entries; strictly validated.

    Only fills family/capability_class/speed/strengths/note for the provided
    ids; anything malformed or out of the whitelist is ignored, and a failed
    call simply leaves the deterministic defaults in place."""
    allowed_families = {"gemini-flash", "gemini-flash-lite", "gemini-pro", "gemma4-api"}
    prompt = ("You are maintaining a model registry. Return STRICT JSON only, no prose, "
              'in the form {"models":[{"name":"<id>","family":"gemini-flash|'
              'gemini-flash-lite|gemini-pro|gemma4-api","capability_class":'
              '"lite|standard|strong","speed":"fast|balanced","strengths":'
              '["chat",...],"note":"<=12 words"}]}. Include every model below '
              "exactly once and nothing else.\n" +
              json.dumps([{"name": m["name"], "context": m.get("in")} for m in added]))
    payload = None
    for model in _assist_candidates(reg, probes, hint, extra)[:3]:
        url = _generate_content_url(model)
        for cfg in ({"maxOutputTokens": 2048, "temperature": 0,
                     "thinkingConfig": {"thinkingBudget": 0}},
                    {"maxOutputTokens": 2048, "temperature": 0}):
            try:
                body = {"contents": [{"parts": [{"text": prompt}]}],
                        "generationConfig": cfg}
                req = urllib.request.Request(
                    url, data=json.dumps(body).encode("utf-8"),
                    headers={"Content-Type": "application/json",
                             "x-goog-api-key": key})
                with _http_open(req, 60) as resp:
                    data = json.loads(resp.read().decode("utf-8"))
                parts = ((data.get("candidates") or [{}])[0]
                         .get("content", {}).get("parts") or [])
                text = "".join(p.get("text", "") for p in parts
                               if isinstance(p, dict) and not p.get("thought"))
                if "{" in text and "}" in text:
                    payload = json.loads(text[text.index("{"): text.rindex("}") + 1])
            except urllib.error.HTTPError as e:
                detail = ""
                try:
                    detail = e.read().decode("utf-8", "replace")
                except Exception:  # noqa: BLE001
                    pass
                if e.code == 400 and "thinking" in detail.lower():
                    continue  # retry without the thinking config
                if e.code == 429:
                    time.sleep(3)  # brief per-minute penalty; try next model
            except Exception:  # noqa: BLE001 - assistance is best-effort
                pass
            break
        if isinstance(payload, dict):
            break
    if not isinstance(payload, dict):
        return 0
    by_name = {m["name"]: m for m in added}
    applied = 0
    for item in payload.get("models", []) if isinstance(payload, dict) else []:
        if not isinstance(item, dict):
            continue
        entry = by_name.get(str(item.get("name") or ""))
        if entry is None:
            continue
        fam = item.get("family")
        if fam in allowed_families:
            entry["family"] = fam
        cls = item.get("capability_class")
        if cls in ("lite", "standard", "strong"):
            entry["capability_class"] = cls
        speed = item.get("speed")
        if speed in ("fast", "balanced"):
            entry["speed"] = speed
        strengths = item.get("strengths")
        if isinstance(strengths, list) and strengths:
            entry["strengths"] = [str(s)[:24] for s in strengths[:5] if str(s).strip()]
        note = item.get("note")
        if isinstance(note, str) and note.strip():
            entry["note"] = note.strip()[:100]
        applied += 1
    return applied


def _merge_registry(live_models, probes, assist=None, key=None, dry_run=False):
    """Reconcile registry.json with the live catalog; assistant input is optional."""
    with state_lock():
        reg = load_registry_strict()
        gem = reg.get("gemini") or {}
        current = [dict(m) for m in (gem.get("models") or [])]
        live = {m["name"]: m for m in live_models}
        eligible = [m for m in live_models
                    if "generateContent" in (m.get("supportedGenerationMethods") or [])
                    and _registry_eligible(m["name"])]

        removed, kept = [], []
        for m in current:
            probe = probes.get(m["name"]) if probes else None
            if m["name"] not in live or (probe and probe["kind"] == "not_found"):
                removed.append(m)
            else:
                kept.append(m)

        kept_names = {m["name"] for m in kept}
        added, added_names = [], set()
        for m in eligible:
            if m["name"] in kept_names or m["name"] in added_names:
                continue
            probe = probes.get(m["name"]) or {}
            if probe.get("kind") == "not_found":
                continue  # listed but retired for this key; do not re-add
            # 429 means "no free access" for premium models (structural), but
            # only "today's quota is spent" for ordinary free models: keep
            # those selectable and record the observation instead of gating.
            premium = (_guess_family(m["name"]) == "gemini-pro"
                       or "-4-" in m["name"].lower())
            gated = probe.get("kind") == "quota" and premium
            entry = _default_registry_entry(m, "gated" if gated else "free")
            if probe.get("kind") == "quota" and not gated:
                entry["note"] = ("quota exhausted at %s probe; free tier continues "
                                 "on reset" % pacific_today())
            added.append(entry)
            added_names.add(m["name"])

        assisted = 0
        if assist and added and key:
            assisted = _assist_registry_entries(added, reg, probes or {}, assist, key,
                                                extra=[m for m in eligible])

        if not dry_run and (added or removed):
            retired = list(gem.get("retired") or [])
            retired += [{"name": m["name"], "removed": pacific_today()}
                        for m in removed]
            overlay = load_discovery_overlay()
            overlay.setdefault("providers", {})["gemini"] = {
                "models": kept + added, "retired": retired[-100:]}
            overlay["updated"] = pacific_today()
            save_discovery_overlay(overlay)

        return {"added": [m["name"] for m in added],
                "removed": [m["name"] for m in removed],
                "unchanged": len(kept),
                "assisted": assisted,
                "dry_run": bool(dry_run)}


OPEN_NET_PROBE_PATH = os.path.join(STATE_DIR, "open_net_probe.json")

# Catalog entries that are not chat models must never enter routing.
OPEN_NET_EXCLUDE_HINTS = ("embed", "rerank", "whisper", "tts",
                          "moderation", "guard", "dall-e", "stable-diffusion")


def _open_net_allowed(base):
    """WAN endpoints must be https; plain http only for loopback (tests)."""
    parsed = urllib.parse.urlparse(base or "")
    if parsed.scheme == "https":
        return True
    host = (parsed.hostname or "").lower()
    return parsed.scheme == "http" and host in ("127.0.0.1", "localhost", "::1")


def open_net_endpoints(reg):
    return [e for e in ((reg.get("open_networks") or {}).get("endpoints") or [])
            if isinstance(e, dict) and e.get("base_url") and e.get("id")]


def _open_net_key(endpoint):
    env = endpoint.get("key_env")
    key = (os.environ.get(env) or "").strip() if env else ""
    if key:
        return key
    cfg = load_json(CONFIG_PATH, {})
    return str(((cfg.get("open_net_keys") or {}).get(endpoint.get("id"))) or "").strip()


def _open_net_headers(endpoint):
    # A real User-Agent is required: Cloudflare-fronted providers (e.g. Groq)
    # 403 the default 'Python-urllib' agent even with a valid key.
    headers = {"User-Agent": "cowcat.ai-Dispatcher/0.9.0"}
    key = _open_net_key(endpoint)
    if key:
        headers["Authorization"] = "Bearer " + key
    return headers


def _open_net_tokens_field(endpoint):
    """Completion-cap field name for an OpenAI-compatible endpoint.

    Groq and Cerebras deprecate `max_tokens` in favour of
    `max_completion_tokens`; other WAN providers keep `max_tokens`. An explicit
    registry `max_tokens_field` wins so new quirks need no code change."""
    endpoint = endpoint or {}
    field = str(endpoint.get("max_tokens_field") or "").strip()
    if field in ("max_tokens", "max_completion_tokens"):
        return field
    if str(endpoint.get("id") or "").lower() in _OPEN_NET_MAX_COMPLETION_TOKEN_ENDPOINTS:
        return "max_completion_tokens"
    return "max_tokens"


def _open_net_number(value):
    if isinstance(value, bool) or value is None:
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if number != number or number in (float("inf"), float("-inf")):
        return None
    return number


def _open_net_first_number(*values):
    for value in values:
        number = _open_net_number(value)
        if number is not None:
            return number
    return None


def _open_net_first_int(*values):
    for value in values:
        if isinstance(value, bool):
            continue
        try:
            number = int(value)
        except (TypeError, ValueError):
            continue
        if number > 0:
            return number
    return None


def _open_net_rows(data):
    """Rows from OpenAI-style, Together-style and bare-list catalogues."""
    if isinstance(data, list):
        return [row for row in data if isinstance(row, dict)]
    if isinstance(data, dict):
        for key in ("data", "models", "results"):
            rows = data.get(key)
            if isinstance(rows, list):
                return [row for row in rows if isinstance(row, dict)]
        if data.get("id") or data.get("name"):
            return [data]
    return []


def _open_net_live_providers(row):
    providers = row.get("providers") if isinstance(row, dict) else None
    if not isinstance(providers, list):
        return []
    rows = [p for p in providers if isinstance(p, dict)]
    live = [p for p in rows
            if str(p.get("status") or "live").lower()
            in ("live", "ok", "available", "ready")]
    return live or rows


def _open_net_flag(flags, keys):
    if not isinstance(flags, dict):
        return None
    values = [flags[key] for key in keys if isinstance(flags.get(key), bool)]
    return any(values) if values else None


def _open_net_string_list(value):
    if not isinstance(value, list):
        return None
    return [str(item) for item in value if isinstance(item, (str, int, float))]


def _open_net_params(value):
    if isinstance(value, list):
        return [str(item) for item in value]
    if isinstance(value, dict):
        return [str(key) for key, enabled in value.items() if enabled is True]
    return None


def _open_net_pricing(raw, discount=None):
    """Normalize a provider's pricing to USD per token.

    OpenRouter/Groq/Cerebras publish per-token `prompt`/`completion` strings;
    Together, DeepInfra and Hugging Face providers publish USD per million under
    `input`/`output` or `input_tokens`/`output_tokens`."""
    if not isinstance(raw, dict):
        return {}
    if raw.get("prompt") is not None or raw.get("completion") is not None:
        prompt = _open_net_first_number(raw.get("prompt"))
        completion = _open_net_first_number(raw.get("completion"))
        cache = _open_net_first_number(raw.get("input_cache_read"),
                                       raw.get("cache_read"))
    else:
        prompt = _open_net_first_number(raw.get("input"),
                                        raw.get("input_tokens"))
        completion = _open_net_first_number(raw.get("output"),
                                            raw.get("output_tokens"))
        cache = _open_net_first_number(raw.get("input_cache_read"),
                                       raw.get("cache_read"),
                                       raw.get("cache_read_tokens"),
                                       raw.get("cached_input"))
        if prompt is not None:
            prompt /= 1e6
        if completion is not None:
            completion /= 1e6
        if cache is not None:
            cache /= 1e6
    cut = _open_net_number(discount)
    if cut is not None and 0.0 <= cut <= 1.0:
        scale = 1.0 - cut
        if prompt is not None:
            prompt *= scale
        if completion is not None:
            completion *= scale
        if cache is not None:
            cache *= scale
    out = {}
    if prompt is not None and prompt >= 0:
        out["prompt"] = prompt
    if completion is not None and completion >= 0:
        out["completion"] = completion
    if cache is not None and cache >= 0:
        out["input_cache_read"] = cache
    return out


def _open_net_provider_pricing(providers):
    inputs, outputs, caches = [], [], []
    for provider in providers:
        raw = provider.get("pricing") if isinstance(provider, dict) else None
        if not isinstance(raw, dict):
            continue
        pin = _open_net_first_number(raw.get("input"), raw.get("input_tokens"))
        pout = _open_net_first_number(raw.get("output"), raw.get("output_tokens"))
        cache = _open_net_first_number(raw.get("input_cache_read"),
                                       raw.get("cache_read"),
                                       raw.get("cache_read_tokens"),
                                       raw.get("cached_input"))
        if pin is not None:
            inputs.append(pin)
        if pout is not None:
            outputs.append(pout)
        if cache is not None:
            caches.append(cache)
    if not (inputs or outputs or caches):
        if any(isinstance(p, dict) and p.get("is_free") is True
               for p in providers):
            return {"prompt": 0.0, "completion": 0.0}
        return {}
    return _open_net_pricing({
        "input": min(inputs) if inputs else None,
        "output": min(outputs) if outputs else None,
        "input_cache_read": min(caches) if caches else None,
    })


def _open_net_provider_capability(providers, bool_key, param_keys):
    explicit = [p.get(bool_key) for p in providers
                if isinstance(p.get(bool_key), bool)]
    if explicit:
        return any(explicit)
    lists = [_open_net_params(p.get("supported_parameters")) for p in providers]
    lists = [set(str(x).lower() for x in values) for values in lists if values]
    if not lists:
        return None
    if any(values & param_keys for values in lists):
        return True
    return False if len(lists) == len(providers) else None


def _open_net_model_meta(row, endpoint_id=None):
    """Normalize one provider catalogue row for dispatch and capability checks."""
    if not isinstance(row, dict):
        return None
    mid = str(row.get("id") or row.get("name") or "").strip()
    if not mid:
        return None
    arch = row.get("architecture") if isinstance(row.get("architecture"), dict) else {}
    providers = _open_net_live_providers(row)
    limits = row.get("limits") if isinstance(row.get("limits"), dict) else {}
    metadata = row.get("metadata") if isinstance(row.get("metadata"), dict) else {}
    caps = row.get("capabilities") if isinstance(row.get("capabilities"), dict) else {}
    model_type = str(row.get("type") or "").strip().lower() or None
    tags = _open_net_string_list(metadata.get("tags") or row.get("tags")) or []
    tag_set = {tag.lower() for tag in tags}
    if not model_type and tags:
        model_type = tags[0].lower()

    params = _open_net_params(row.get("supported_parameters"))
    features = _open_net_string_list(row.get("supported_features"))
    params_from_providers = []
    for provider in providers:
        params_from_providers.extend(
            _open_net_params(provider.get("supported_parameters")) or [])
    if params_from_providers:
        params = sorted(set((params or []) + params_from_providers))

    reported = {}

    def put_flag(name, value):
        if isinstance(value, bool):
            reported[name] = value

    put_flag("tools", _open_net_flag(
        caps, ("tools", "function_calling", "tool_calling")))
    put_flag("json", _open_net_flag(
        caps, ("structured_outputs", "structured_output",
               "response_format", "json_mode")))
    put_flag("vision", _open_net_flag(caps, ("vision",)))
    put_flag("stream", _open_net_flag(caps, ("streaming", "stream")))
    if "tools" not in reported and providers:
        put_flag("tools", _open_net_provider_capability(
            providers, "supports_tools", _OPEN_NET_TOOL_FEATURES))
    if "json" not in reported and providers:
        put_flag("json", _open_net_provider_capability(
            providers, "supports_structured_output", _OPEN_NET_JSON_FEATURES))
    if features is not None:
        feature_set = {str(x).lower() for x in features}
        if "tools" not in reported:
            put_flag("tools", bool(feature_set & _OPEN_NET_TOOL_FEATURES))
        if "json" not in reported:
            put_flag("json", bool(feature_set & _OPEN_NET_JSON_FEATURES))
    if params is not None:
        param_set = {str(x).lower() for x in params}
        if "tools" not in reported:
            put_flag("tools", bool(param_set & _OPEN_NET_TOOL_FEATURES))
        if "json" not in reported:
            put_flag("json", bool(param_set & _OPEN_NET_JSON_FEATURES))

    provider_contexts = [_open_net_first_int(p.get("context_length"))
                         for p in providers]
    provider_contexts = [n for n in provider_contexts if n]
    context = _open_net_first_int(
        row.get("context_length"),
        row.get("context_window"),
        row.get("max_context_length"),
        row.get("max_model_len"),
        limits.get("max_context_length"),
        limits.get("max_context_window_tokens"),
        metadata.get("context_length"),
        min(provider_contexts) if provider_contexts else None,
        (row.get("top_provider") or {}).get("context_length")
        if isinstance(row.get("top_provider"), dict) else None,
    )
    provider_outputs = [_open_net_first_int(p.get("max_completion_tokens"))
                        for p in providers]
    provider_outputs = [n for n in provider_outputs if n]
    max_out = _open_net_first_int(
        row.get("max_completion_tokens"),
        row.get("max_output_length"),
        row.get("max_output_tokens"),
        limits.get("max_completion_tokens"),
        limits.get("max_output_tokens"),
        metadata.get("max_tokens"),
        min(provider_outputs) if provider_outputs else None,
    )
    # DeepInfra restates the context ceiling in `max_tokens`; that is not an
    # output budget when the two are equal.
    if max_out and context and max_out >= context:
        max_out = None

    inputs = arch.get("input_modalities")
    if not isinstance(inputs, list):
        inputs = row.get("input_modalities")
    outputs = arch.get("output_modalities")
    if not isinstance(outputs, list):
        outputs = row.get("output_modalities")
    inputs = list(inputs) if isinstance(inputs, list) else None
    outputs = list(outputs) if isinstance(outputs, list) else None
    modality = arch.get("modality") or row.get("modality")
    modality = str(modality) if modality else None

    if inputs is None and caps:
        if caps.get("vision") is True:
            inputs = ["text", "image"]
        elif caps.get("completion_chat") or caps.get("completion_fim"):
            inputs = ["text"]
    if outputs is None and caps \
            and (caps.get("completion_chat") or caps.get("completion_fim")):
        outputs = ["text"]
    if inputs is None and tag_set:
        if tag_set & {"vision", "vlm"}:
            inputs = ["text", "image"]
        elif "stt" in tag_set:
            inputs = ["audio"]
        elif tag_set & {"chat", "embed", "tts"}:
            inputs = ["text"]
    if outputs is None and tag_set:
        if "image-gen" in tag_set:
            outputs = ["image"]
        elif "video-gen" in tag_set:
            outputs = ["video"]
        elif "tts" in tag_set:
            outputs = ["audio"]
        elif "embed" in tag_set:
            outputs = ["embeddings"]
        elif "stt" in tag_set:
            outputs = ["text"]
        elif tag_set & {"chat", "vlm"}:
            outputs = ["text"]
    if model_type in ("embedding", "embed"):
        outputs = outputs or ["embeddings"]
        modality = modality or "embedding"
    elif model_type in ("image", "image-gen", "image-generation"):
        outputs = outputs or ["image"]
        modality = modality or "image"
    elif model_type in ("tts", "audio", "audio-gen"):
        outputs = outputs or ["audio"]
        modality = modality or "audio"
    elif model_type in ("stt", "transcription"):
        modality = modality or "transcription"
    elif model_type in ("rerank", "reranker", "moderation", "guard",
                        "video-gen"):
        modality = modality or model_type
    elif model_type in ("chat", "vlm", "language", "text"):
        outputs = outputs or ["text"]
        modality = modality or "text"

    pricing = {}
    if isinstance(metadata.get("pricing"), dict) and metadata.get("pricing"):
        pricing = _open_net_pricing(metadata.get("pricing"),
                                    metadata.get("discount"))
    elif isinstance(row.get("pricing"), dict) and row.get("pricing"):
        pricing = _open_net_pricing(row.get("pricing"))
    elif providers:
        pricing = _open_net_provider_pricing(providers)

    return {
        "context_length": context,
        "max_output_tokens": max_out,
        "input_modalities": inputs,
        "output_modalities": outputs,
        "modality": modality,
        "pricing": pricing,
        "supported_parameters": params,
        "supported_features": features,
        "reported_capabilities": reported or None,
        "model_type": model_type,
        "n_ctx": (row.get("meta") or {}).get("n_ctx")
        if isinstance(row.get("meta"), dict) else None,
    }


def probe_open_network(endpoint, timeout=4):
    """WAN probe that costs nothing: one /models GET, no generation."""
    base = endpoint["base_url"].rstrip("/")
    if not _open_net_allowed(base):
        return {"status": -1, "kind": "insecure_url", "models": [], "ms": 0,
                "detail": "endpoint must be https (http only for loopback)"}
    url = _probe_models_url(base, endpoint.get("models_path"))
    req = urllib.request.Request(url,
                                 headers=_open_net_headers(endpoint))
    t0 = time.time()
    try:
        with _NO_REDIRECT_OPENER.open(req, timeout=timeout) as resp:
            payload = resp.read(1_500_000).decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        if e.code in (301, 302, 303, 307, 308):
            kind = "redirect"  # never followed: it could carry the key elsewhere
        else:
            kind = "auth" if e.code in (401, 403) else "http_%d" % e.code
        return {"status": e.code, "kind": kind, "models": [],
                "ms": int((time.time() - t0) * 1000)}
    except Exception as e:  # noqa: BLE001 - DNS/TLS/timeout are all expected
        kind = "timeout" if "timed out" in str(e).lower() else "unreachable"
        return {"status": -1, "kind": kind, "models": [],
                "ms": int((time.time() - t0) * 1000), "detail": str(e)[:120]}
    try:
        data = json.loads(payload)
    except ValueError:
        return {"status": 200, "kind": "bad_response", "models": [],
                "ms": int((time.time() - t0) * 1000),
                "detail": "catalogue body is not JSON"}
    rows = []
    for row in _open_net_rows(data):
        mid = str(row.get("id") or row.get("name") or "").strip()
        if not mid:
            continue
        rows.append((mid, row))
    models = sorted({mid for mid, _row in rows})
    model_meta = {}
    for mid, row in rows:
        meta = _open_net_model_meta(row, endpoint.get("id"))
        if meta:
            model_meta[mid] = meta
    return {"status": 200, "kind": "ok", "models": models,
            "model_meta": model_meta, "ms": int((time.time() - t0) * 1000)}


def _open_model_kind(mid, meta):
    """Classify an open-net model from its output surface.

    Input modalities matter for vision capability; they must not turn a
    `text+image->text` chat model into an image-generation model."""
    meta = meta or {}
    outs = " ".join(str(x).lower()
                    for x in (meta.get("output_modalities") or []))
    modality = str(meta.get("modality") or "").lower()
    out_modality = modality.split("->", 1)[1] if "->" in modality else modality
    model_type = str(meta.get("model_type") or "").lower()
    if model_type in ("embedding", "embed"):
        return "embedding"
    if model_type in ("image", "image-gen", "image-generation"):
        return "image"
    if model_type in ("tts", "audio", "audio-gen"):
        return "tts"
    if model_type in ("stt", "transcription"):
        return "transcribe"
    if model_type in ("rerank", "reranker"):
        return "rerank"
    if model_type in ("moderation", "guard"):
        return "moderation"
    if model_type in ("video-gen",):
        return "image"
    surface = outs or out_modality
    if "embedding" in surface or "embed" in surface:
        return "embedding"
    if "image" in surface or "video" in surface:
        return "image"
    if "audio" in surface or "speech" in surface:
        return "tts"
    low = str(mid).lower()
    if "guard" in low or "moderation" in low:
        return "moderation"
    if "embed" in low:
        return "embedding"
    if "rerank" in low:
        return "rerank"
    if "whisper" in low or "transcribe" in low:
        return "transcribe"
    if "tts" in low or "orpheus" in low:
        return "tts"
    if "dall-e" in low or "stable-diffusion" in low or "flux" in low:
        return "image"
    return "chat"


def _open_model_specialty(mid):
    low = str(mid).lower()
    if "coder" in low or "starcoder" in low or "-code" in low:
        return "code"
    return None


def _per_mtok(value):
    try:
        return round(float(value) * 1e6, 6) if value is not None else None
    except (TypeError, ValueError):
        return None


OPEN_CAPABILITY_TTL_DAYS = 14
# A continued streak of successful calls refreshes the observation timestamp at
# most once a day, so an actively used capability never expires while idle
# facts still age out and get re-evaluated.
CAPABILITY_REFRESH_SECONDS = 24 * 3600
CAPABILITY_OBS_PATH = os.path.join(STATE_DIR, "capability_observations.json")


def open_net_capabilities(meta, kind="chat"):
    """(capabilities, sources) for one open-network model from /models.

    Providers publish different metadata shapes: OpenRouter `supported_parameters`,
    Groq `supported_features`, Cerebras/Mistral `capabilities`, Hugging Face
    per-provider booleans, DeepInfra tags, and NVIDIA none at all. Absence is
    `None` (unknown), never `False`: a missing parameter list is not evidence
    that the model rejects tools, and treating it as false silently locked
    whole providers out of `dispatch --needs tools`."""
    meta = meta or {}
    if kind == "embedding":
        caps = {"text": True, "vision": False, "tools": False, "json": False,
                "stream": False, "embedding": True}
        sources = {k: "adapter" for k in ("vision", "tools", "json")}
        return caps, sources
    reported = meta.get("reported_capabilities")
    reported = reported if isinstance(reported, dict) else {}

    def reported_flag(name):
        value = reported.get(name)
        return value if isinstance(value, bool) else None

    params = meta.get("supported_parameters")
    params_known = isinstance(params, list)
    param_set = {str(x).lower() for x in (params or [])}
    features = meta.get("supported_features")
    features_known = isinstance(features, list)
    feature_set = {str(x).lower() for x in (features or [])}

    def capability(name):
        published = reported_flag(name)
        if published is not None:
            return published
        names = (_OPEN_NET_TOOL_FEATURES if name == "tools"
                 else _OPEN_NET_JSON_FEATURES)
        if features_known:
            return bool(feature_set & names)
        if params_known:
            return bool(param_set & names)
        return None

    inputs = meta.get("input_modalities")
    inputs_known = isinstance(inputs, list) and len(inputs) > 0
    input_set = {str(x).lower() for x in (inputs or [])}
    modality = str(meta.get("modality") or "").lower()
    if inputs_known:
        vision = "image" in input_set
    elif reported_flag("vision") is not None:
        vision = reported_flag("vision")
    elif "vision" in modality or "image" in modality:
        vision = True
    else:
        vision = None
    tools = capability("tools")
    structured = capability("json")
    stream = reported_flag("stream")
    if stream is None:
        stream = True
    caps = {
        "text": True,
        "vision": vision,
        "tools": tools,
        "json": structured,
        "stream": stream,
        "embedding": False,
    }
    sources = {
        "tools": "provider_metadata" if tools is not None else "unknown",
        "json": "provider_metadata" if structured is not None else "unknown",
        "vision": "provider_metadata" if vision is not None else "unknown",
    }
    return caps, sources


def _capability_obs_load():
    d = load_json(CAPABILITY_OBS_PATH, {"version": 1, "models": {}})
    if not isinstance(d, dict) or not isinstance(d.get("models"), dict):
        return {"version": 1, "models": {}}
    return d


def capability_observations():
    """Learned capability measurements recorded from real call outcomes."""
    return _capability_obs_load().get("models") or {}


def record_capability_observation(model, capability, supported, evidence=None):
    """Persist one measured capability fact (success or rejection)."""
    model = canonical_model(model)
    if not model:
        return
    with state_lock():
        d = _capability_obs_load()
        entry = d["models"].setdefault(model, {})
        prev = entry.get(capability) if isinstance(entry.get(capability), dict) else {}
        if prev.get("value") is supported and prev.get("evidence"):
            age = _observation_age(prev.get("observed"))
            if age is not None and age < CAPABILITY_REFRESH_SECONDS:
                return  # same finding recorded already; avoid a write per call
        entry[capability] = {
            "value": bool(supported), "observed": now_iso(),
            "evidence": (evidence or "")[:160],
        }
        d["models"][model] = entry
        save_json(CAPABILITY_OBS_PATH, d)


def _observation_age(observed, now=None):
    """Seconds since an ISO observation timestamp, or None if unreadable."""
    try:
        when = datetime.fromisoformat(str(observed or ""))
    except (TypeError, ValueError):
        return None
    now = now or datetime.now(PACIFIC)
    if when.tzinfo is not None and now.tzinfo is None:
        now = now.replace(tzinfo=when.tzinfo)
    elif when.tzinfo is None and now.tzinfo is not None:
        when = when.replace(tzinfo=now.tzinfo)
    return (now - when).total_seconds()


def learned_capability(model, capability, now=None):
    """Fresh learned value for a capability, or None when absent/stale.

    Observations expire after OPEN_CAPABILITY_TTL_DAYS so capability facts are
    re-evaluated regularly instead of pinning a model after one bad call."""
    obs = capability_observations().get(canonical_model(model)) or {}
    item = obs.get(capability)
    if not isinstance(item, dict) or not isinstance(item.get("value"), bool):
        return None
    age = _observation_age(item.get("observed"), now=now)
    if age is None or age > OPEN_CAPABILITY_TTL_DAYS * 86400:
        return None
    return item["value"]


def effective_capability(model, caps, capability):
    """A fresh measurement wins over the registry claim; else the claim."""
    learned = learned_capability(model, capability)
    if learned is not None:
        return learned
    return (caps or {}).get(capability)


def merge_open_networks(reg, results, limit_per_endpoint=12):
    """Add reachable endpoints' chat and embedding models with real metadata.

    Metadata (context, vision/tools, pricing, kind) comes from /models.
    Capabilities the provider does not publish stay unknown (None) with their
    source recorded; measured call outcomes can override them later. Non-chat,
    non-embedding models (rerank/audio/image/tts/moderation) are tagged by kind
    but not added yet. Deduped by open:<endpoint>:<model>; capped per kind."""
    prov = reg.setdefault("open-net", {})
    models = prov.setdefault("models", [])
    existing = {m.get("id") for m in models if isinstance(m, dict)}
    seen = {(m.get("endpoint"), m.get("api_model")) for m in models
            if isinstance(m, dict)}
    added = []
    for ep in open_net_endpoints(reg):
        res = results.get(ep["id"]) or {}
        if res.get("kind") != "ok" or not _open_net_key(ep):
            continue  # catalog readable but inference needs a key: not selectable yet
        meta_map = res.get("model_meta") or {}
        counts = {"chat": 0, "embedding": 0}
        for mid in res.get("models", []):
            meta = meta_map.get(mid) or {}
            kind = _open_model_kind(mid, meta)
            if kind not in counts:
                continue
            ident = "open:%s:%s" % (ep["id"], mid)
            price = meta.get("pricing") or {}
            specialty = _open_model_specialty(mid)
            caps, cap_sources = open_net_capabilities(meta, kind)
            fields = {
                "api_model": mid, "endpoint": ep["id"], "kind": kind,
                "context": int(meta.get("context_length") or meta.get("n_ctx") or 0) or None,
                "max_output_tokens": meta.get("max_output_tokens"),
                "capabilities": caps,
                "capability_sources": cap_sources,
                "speed": "balanced",
                "strengths": (["code", "reasoning", "chat"] if specialty == "code" else ["chat"]),
                "specialty": specialty,
                "privacy": "hosted", "max_concurrency": 1,
                "capability_class": "strong" if specialty == "code" else "standard",
                "pricing": {"in_per_mtok": _per_mtok(price.get("prompt")),
                            "out_per_mtok": _per_mtok(price.get("completion"))},
                "note": ("open network %s (%s); metadata from /models"
                         % (ep["id"], kind)),
            }
            existing_entry = next((m for m in models
                                   if isinstance(m, dict) and m.get("id") == ident), None)
            if existing_entry is not None:
                # Refresh metadata on an existing entry instead of skipping it,
                # but keep a prior higher capability_class unless it's a coder.
                for k, v in fields.items():
                    if k == "capability_class" and existing_entry.get(k) \
                            and specialty != "code":
                        continue
                    existing_entry[k] = v
                continue
            if counts[kind] >= limit_per_endpoint or (ep["id"], mid) in seen:
                continue
            entry = {"id": ident, "tier": "free", "family": "open-net"}
            entry.update(fields)
            models.append(entry)
            existing.add(ident)
            seen.add((ep["id"], mid))
            added.append(ident)
            counts[kind] += 1
    return added


def _config_write_locked(mutate):
    """Read-modify-write the dispatcher config under the state lock.

    Shares the lock with the paid toggle so two app instances (or a CLI) can
    never interleave and drop each other's settings. Always leaves it 0600."""
    with state_lock():
        cfg = load_json(CONFIG_PATH, {})
        if not isinstance(cfg, dict):
            cfg = {}
        mutate(cfg)
        save_json(CONFIG_PATH, cfg)
        try:
            os.chmod(CONFIG_PATH, 0o600)
        except OSError:
            pass
        return cfg


def _key_provider_target(provider):
    """Resolve a provider id to its own key slot.

    Every provider gets a separate slot: Gemini uses the top-level `api_key`,
    open-network providers use `open_net_keys.<id>`, and llama-swap servers use
    `llamaswap_keys.<id>`. Returning the slot per provider is what keeps one
    provider's key from overwriting another's. LM Studio is env-only (`storable`
    is False). Returns None for an unknown provider id."""
    pid = str(provider or "gemini").strip().lower()
    if pid == "gemini":
        return {"id": "gemini", "name": "Google Gemini", "category": "gemini",
                "env_var": "GEMINI_API_KEY", "section": None,
                "storable": True}
    try:
        reg = load_registry_strict()
    except SystemExit:
        reg = {}
    for ep in open_net_endpoints(reg):
        if str(ep.get("id") or "").strip().lower() == pid:
            return {"id": str(ep.get("id")), "name": str(ep.get("name") or pid),
                    "category": "open_net",
                    "env_var": str(ep.get("key_env") or "").strip(),
                    "section": "open_net_keys", "storable": True}
    for server in _llamaswap_servers():
        if str(server.get("id") or "").strip().lower() == pid:
            return {"id": str(server.get("id")),
                    "name": str(server.get("name") or server.get("id")),
                    "category": "llamaswap",
                    "env_var": str(server.get("key_env") or "").strip(),
                    "section": "llamaswap_keys", "storable": True}
    if pid == "lmstudio":
        return {"id": "lmstudio", "name": "LM Studio", "category": "local",
                "env_var": "LMSTUDIO_API_KEY", "section": None,
                "storable": False}
    return None


def _config_key_value(cfg, target):
    """The stored value for one provider slot (empty when absent)."""
    if not isinstance(cfg, dict):
        return ""
    if target["category"] == "gemini":
        return str(cfg.get("api_key") or "").strip()
    block = cfg.get(target["section"])
    if isinstance(block, dict):
        return str(block.get(target["id"]) or "").strip()
    return ""


def _set_config_key_value(cfg, target, value):
    """Write only the chosen provider's slot; every other key is untouched."""
    if target["category"] == "gemini":
        cfg["api_key"] = value
        return
    block = cfg.get(target["section"])
    if not isinstance(block, dict):
        block = {}
    if value:
        block[target["id"]] = value
    else:
        block.pop(target["id"], None)
    cfg[target["section"]] = block


def _env_key_for(target):
    var = (target.get("env_var") or "").strip()
    return (os.environ.get(var) or "").strip() if var else ""


def cmd_key(args):
    """Store, clear or inspect one provider's API key.

    The key is read from stdin, never argv, so it cannot leak through `ps` or
    shell history, and it is never echoed back. The dispatcher owns a 0600
    config file outside the app bundle, so the app never has to hold the secret
    (or ask the login Keychain for it after every rebuild). `--provider`
    selects the provider (default `gemini`); each provider has its own slot so
    saving one key can never overwrite another."""
    action = getattr(args, "action", "status") or "status"
    if action == "list":
        payload = list_keys_snapshot(
            reveal=bool(getattr(args, "reveal", False)))
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            for entry in payload["providers"]:
                state = entry["source"] if entry["configured"] else "not set"
                extra = ("  " + entry["value"]) if entry.get("value") else ""
                print("%-12s %-10s %s%s" % (entry["id"], entry["category"],
                                             state, extra))
        return 0
    provider = (getattr(args, "provider", None) or "gemini").strip().lower()
    target = _key_provider_target(provider)
    if target is None:
        fail(EXIT_FAIL, "unknown_provider",
             "unknown provider %r (list providers with: router.py key list)"
             % provider)
    env_key = _env_key_for(target)
    if action == "set":
        if not target["storable"]:
            fail(EXIT_FAIL, "env_only_key",
                 "the %s key comes from %s and is not stored in config"
                 % (target["id"], target.get("env_var") or "the environment"))
        key = sys.stdin.read().strip()
        if not key:
            fail(EXIT_FAIL, "empty_key",
                 "no key on stdin (try: pbpaste | router.py key set --provider %s)"
                 % target["id"])
        if any(ch in key for ch in " \t\r\n"):
            fail(EXIT_FAIL, "bad_key",
                 "the key must be a single token with no whitespace")

        def _store(cfg):
            _set_config_key_value(cfg, target, key)

        _config_write_locked(_store)
        payload = {"schema": 1, "stored": True, "provider": target["id"],
                   "category": target["category"], "path": CONFIG_PATH,
                   "env_override": bool(env_key)}
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            print("stored %s key in %s" % (target["id"], CONFIG_PATH))
            if env_key:
                print("note: %s in the environment still wins"
                      % target.get("env_var"), file=sys.stderr)
        return 0
    if action == "clear":
        if not target["storable"]:
            fail(EXIT_FAIL, "env_only_key",
                 "the %s key comes from %s and is not stored in config"
                 % (target["id"], target.get("env_var") or "the environment"))

        def _clear(cfg):
            _set_config_key_value(cfg, target, "")

        _config_write_locked(_clear)
        payload = {"schema": 1, "stored": False, "provider": target["id"],
                   "category": target["category"], "path": CONFIG_PATH}
        if args.json:
            print(json.dumps(payload, indent=2))
        else:
            print("cleared %s key from %s" % (target["id"], CONFIG_PATH))
        return 0
    cfg = load_json(CONFIG_PATH, {})
    stored = bool(_config_key_value(cfg, target))
    payload = {"schema": 1,
               "provider": target["id"],
               "category": target["category"],
               "configured": bool(env_key) or stored,
               "source": "env" if env_key else ("config" if stored else "none"),
               "env_override": bool(env_key),
               "stored": stored,
               "path": CONFIG_PATH}
    if target.get("env_var"):
        payload["env_var"] = target["env_var"]
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print("provider: %s (%s)" % (target["name"], target["id"]))
        print("source  : %s" % payload["source"])
        print("config  : %s" % CONFIG_PATH)
        if env_key:
            print("note    : %s is set in the environment and wins"
                  % target.get("env_var"))
    return 0


def cmd_paid(args):
    """Shared paid-model toggle: one setting for every cowcat.ai instance."""
    reg = load_registry_strict()
    action = getattr(args, "action", "status") or "status"
    if action in ("enable", "disable"):
        set_paid_enabled(action == "enable")
    payload = {"paid_enabled": paid_enabled(),
               "billing_active": bool(reg.get("billing_active")),
               "shared_with": "all cowcat.ai instances on this machine",
               "ladder": ["free", "free-complex", "paid", "paid-complex"]}
    if getattr(args, "json", False):
        print(json.dumps(payload, indent=2))
    else:
        print("paid models: %s (shared by every instance on this machine)"
              % ("enabled" if payload["paid_enabled"] else "disabled"))
    return 0


COPILOT_CACHE_PATH = os.path.join(STATE_DIR, "copilot_models.json")
COPILOT_BASE_DEFAULT = "https://api.githubcopilot.com"
COPILOT_USER_URL_DEFAULT = "https://api.github.com/copilot_internal/user"
COPILOT_TOKEN_TTL_SECONDS = 60
COPILOT_CACHE_TTL_SECONDS = 6 * 3600
_COPILOT_TOKEN_CACHE = {"token": None, "at": 0.0}
_COPILOT_REFRESH_AT = {"at": 0.0}
_COPILOT_CHECK_AT = {"at": 0.0}


def _copilot_base_url():
    return (os.environ.get("COWCAT_AI_COPILOT_BASE_URL")
            or COPILOT_BASE_DEFAULT).rstrip("/")


def _copilot_user_url():
    return (os.environ.get("COWCAT_AI_COPILOT_USER_URL")
            or COPILOT_USER_URL_DEFAULT).rstrip("/")


def _locate_gh():
    candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"]
    for directory in (os.environ.get("PATH") or "").split(os.pathsep):
        if directory:
            candidates.append(os.path.join(directory, "gh"))
    for cand in candidates:
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def _copilot_token(force=False):
    """GH_TOKEN/GITHUB_TOKEN, else `gh auth token` (cached briefly)."""
    env = (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
           or "").strip()
    if env:
        return env
    now = time.time()
    cached = _COPILOT_TOKEN_CACHE
    if not force and cached.get("token") \
            and now - float(cached.get("at") or 0) < COPILOT_TOKEN_TTL_SECONDS:
        return cached["token"]
    gh = _locate_gh()
    if not gh:
        return None
    try:
        proc = subprocess.run([gh, "auth", "token"], capture_output=True,
                              text=True, timeout=5)
    except Exception:  # noqa: BLE001 - auth lookup is best-effort
        return None
    token = (proc.stdout or "").strip() if proc.returncode == 0 else ""
    if token:
        _COPILOT_TOKEN_CACHE.update(token=token, at=now)
    return token or None


def _copilot_configured():
    """Cheap configured check for status/manifest (never spawns gh)."""
    if (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
            or "").strip():
        return True
    if _COPILOT_TOKEN_CACHE.get("token"):
        return True
    if _locate_gh():
        return True
    return bool(load_copilot_catalog().get("models"))


def _copilot_headers(token):
    return {
        "Authorization": "Bearer " + token,
        "Accept": "application/json",
        "Content-Type": "application/json",
        "User-Agent": "GitHubCopilotChat/0.26.7",
        "Copilot-Integration-Id": "vscode-chat",
        "Editor-Version": "vscode/1.100.0",
        "X-GitHub-Api-Version": "2026-08-01",
    }


def _copilot_uses_max_completion_tokens(model):
    """Copilot GPT/reasoning ids reject max_tokens with a bare 400."""
    low = str(model or "").lower()
    contains = provider_contract(
        "copilot", "max_completion_tokens", "contains", default=[])
    if any(str(part).lower() in low for part in contains):
        return True
    bare = low.rsplit("/", 1)[-1]
    prefixes = provider_contract(
        "copilot", "max_completion_tokens", "bare_prefixes", default=[])
    return bare.startswith(tuple(str(p).lower() for p in prefixes))


def _opt_int(value):
    try:
        return int(value) if value is not None else None
    except (TypeError, ValueError):
        return None


def _copilot_catalog_row(row, auto_only=False):
    """Normalize one Copilot /models row for dispatch and calls."""
    if not isinstance(row, dict):
        return None
    mid = str(row.get("id") or "").strip()
    if not mid or "embedding" in mid.lower():
        return None
    caps = row.get("capabilities") if isinstance(row.get("capabilities"), dict) else {}
    typ = str(caps.get("type") or "").lower()
    if typ and typ != "chat":
        return None
    policy = row.get("policy") if isinstance(row.get("policy"), dict) else {}
    if str(policy.get("state") or "").lower() == "disabled":
        return None
    endpoints = [str(e) for e in (row.get("supported_endpoints") or [])
                 if isinstance(e, str)]
    supports_chat = (not endpoints) or ("/chat/completions" in endpoints)
    responses_only = (not supports_chat) and ("/responses" in endpoints)
    if not supports_chat and not responses_only:
        return None
    if auto_only:
        billing = row.get("billing") if isinstance(row.get("billing"), dict) else {}
        prices = billing.get("token_prices") if isinstance(billing.get("token_prices"), dict) else {}
        if (_opt_int(prices.get("batch_size")) or 0) > 0:
            return None
        restricted = billing.get("restricted_to")
        if isinstance(restricted, list) and restricted \
                and "free" not in [str(x).lower() for x in restricted]:
            return None
    limits = caps.get("limits") if isinstance(caps.get("limits"), dict) else {}
    supports = caps.get("supports") if isinstance(caps.get("supports"), dict) else {}
    tools = supports.get("tool_calls")
    vision = supports.get("vision")
    efforts = supports.get("reasoning_effort")
    if isinstance(efforts, bool):
        effort_list = ["low", "medium", "high"] if efforts else []
    elif isinstance(efforts, list):
        effort_list = [str(x) for x in efforts if isinstance(x, str)]
    else:
        effort_list = []
    return {
        "api_model": mid,
        "transport": "responses" if responses_only else "chat",
        "context": _opt_int(limits.get("max_context_window_tokens")),
        "max_output_tokens": _opt_int(limits.get("max_output_tokens")),
        "tools": tools if isinstance(tools, bool) else None,
        "vision": vision if isinstance(vision, bool) else None,
        "reasoning_effort": effort_list,
    }


def _copilot_registry_model(row):
    mid = str(row.get("api_model") or "").strip()
    if not mid:
        return None
    tools = row.get("tools") if isinstance(row.get("tools"), bool) else None
    vision = row.get("vision") if isinstance(row.get("vision"), bool) else None
    low = mid.lower()
    specialty = "code" if ("codex" in low or "code" in low) else None
    transport = row.get("transport") or "chat"
    return {
        "id": "copilot:%s" % mid,
        "name": "copilot:%s" % mid,
        "api_model": mid,
        "provider": "copilot",
        "tier": "free",
        "family": "copilot",
        "kind": "chat",
        "context": row.get("context"),
        "capabilities": {"text": True, "vision": vision, "tools": tools,
                         "json": None, "stream": True},
        "capability_sources": {
            "tools": "provider_metadata" if tools is not None else "unknown",
            "json": "unknown",
            "vision": "provider_metadata" if vision is not None else "unknown",
        },
        "transport": transport,
        "reasoning_effort": row.get("reasoning_effort") or [],
        "max_output_tokens": row.get("max_output_tokens"),
        "speed": "balanced",
        "strengths": (["chat", "code", "reasoning"] if specialty == "code"
                      else ["chat"]),
        "specialty": specialty,
        "privacy": "hosted",
        "max_concurrency": 2,
        "capability_class": "strong" if specialty == "code" else "standard",
        "note": "GitHub Copilot (%s); catalog from /models" % transport,
    }


def probe_copilot(timeout=8):
    """Fetch the GitHub Copilot model catalog (free /models GET)."""
    token = _copilot_token()
    if not token:
        return {"kind": "no_token", "status": -1, "models": [], "ms": 0,
                "detail": "no gh login or GH_TOKEN available"}
    base = _copilot_base_url()
    if not _open_net_allowed(base):
        return {"kind": "insecure_url", "status": -1, "models": [], "ms": 0,
                "detail": "Copilot base URL must be https (http only for loopback)"}
    t0 = time.time()
    try:
        req = urllib.request.Request(base + "/models",
                                     headers=_copilot_headers(token))
        with _NO_REDIRECT_OPENER.open(req, timeout=timeout) as resp:
            data = json.loads(resp.read(1_500_000).decode("utf-8", "replace"))
    except urllib.error.HTTPError as e:
        if e.code in (301, 302, 303, 307, 308):
            kind = "redirect"
        elif e.code in (401, 403):
            kind = "auth"
        else:
            kind = "http_%d" % e.code
        return {"kind": kind, "status": e.code, "models": [],
                "ms": int((time.time() - t0) * 1000)}
    except Exception as e:  # noqa: BLE001 - DNS/TLS/timeout are expected
        kind = "timeout" if "timed out" in str(e).lower() else "unreachable"
        return {"kind": kind, "status": -1, "models": [],
                "ms": int((time.time() - t0) * 1000), "detail": str(e)[:120]}
    rows = data.get("data") if isinstance(data, dict) else None
    if not isinstance(rows, list):
        return {"kind": "bad_response", "status": 200, "models": [],
                "ms": int((time.time() - t0) * 1000)}
    auto_only = False
    user_url = _copilot_user_url()
    if _open_net_allowed(user_url):
        try:
            ureq = urllib.request.Request(user_url,
                                          headers=_copilot_headers(token))
            with _NO_REDIRECT_OPENER.open(ureq, timeout=timeout) as resp:
                user = json.loads(resp.read(100_000).decode("utf-8", "replace"))
            sku = str((user or {}).get("access_type_sku") or "").lower() \
                if isinstance(user, dict) else ""
            auto_only = any(x in sku for x in ("free", "educat", "student"))
        except Exception:  # noqa: BLE001 - plan lookup is an optimization
            auto_only = False
    models = []
    for row in rows:
        item = _copilot_catalog_row(row, auto_only=auto_only)
        if item:
            models.append(item)
    return {"kind": "ok", "status": 200, "models": models,
            "auto_only_plan": auto_only,
            "ms": int((time.time() - t0) * 1000)}


def load_copilot_catalog():
    d = load_json(COPILOT_CACHE_PATH, {})
    return d if isinstance(d, dict) else {}


def copilot_catalog_age_seconds(now=None):
    fetched = _probe_fetched_epoch(load_copilot_catalog().get("fetched"))
    if fetched is None:
        return None
    return max(0.0, (time.time() if now is None else now) - fetched)


def copilot_catalog_stale(max_age_seconds=COPILOT_CACHE_TTL_SECONDS, now=None):
    age = copilot_catalog_age_seconds(now=now)
    return age is None or age > max_age_seconds


def save_copilot_catalog(result):
    payload = {
        "fetched": now_iso(),
        "kind": result.get("kind"),
        "auto_only_plan": bool(result.get("auto_only_plan")),
        "models": result.get("models") or [],
    }
    with state_lock():
        save_json(COPILOT_CACHE_PATH, payload)
    return payload


def refresh_copilot_catalog(timeout=8):
    res = probe_copilot(timeout=timeout)
    if res.get("kind") == "ok":
        save_copilot_catalog(res)
    return res


def schedule_copilot_refresh_if_stale(
        max_age_seconds=COPILOT_CACHE_TTL_SECONDS, timeout=8):
    """TTL re-probe of the Copilot catalog on a daemon thread (idle runner)."""
    if sensitive_mode() or not _copilot_configured():
        return False
    now = time.time()
    if now - _COPILOT_REFRESH_AT["at"] < min(60.0, max_age_seconds):
        return False
    if now - _COPILOT_CHECK_AT["at"] < OPEN_NET_CHECK_INTERVAL_SECONDS:
        return False
    _COPILOT_CHECK_AT["at"] = now
    if not copilot_catalog_stale(max_age_seconds, now=now):
        return False
    _COPILOT_REFRESH_AT["at"] = now

    def _run():
        try:
            refresh_copilot_catalog(timeout=timeout)
        except Exception:  # noqa: BLE001 - best-effort re-evaluation
            return

    threading.Thread(target=_run, name="copilot-refresh", daemon=True).start()
    return True


def cmd_probe_copilot(args):
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; Copilot probing is blocked")
    if getattr(args, "if_stale", None) is not None \
            and not copilot_catalog_stale(float(args.if_stale)):
        payload = {"probed": 0, "skipped": "fresh",
                   "age_s": round(copilot_catalog_age_seconds() or 0.0, 1)}
        if getattr(args, "json", False):
            print(json.dumps(payload, indent=2))
        else:
            print("Copilot catalog is fresh (%.0fs old); skipped"
                  % payload["age_s"])
        return 0
    res = probe_copilot(timeout=max(1, int(getattr(args, "timeout", 8))))
    added = 0
    if res.get("kind") == "ok":
        save_copilot_catalog(res)
        added = len(res.get("models") or [])
    payload = {"probed": 1, "kind": res.get("kind"),
               "models": added, "added": added,
               "auto_only_plan": bool(res.get("auto_only_plan")),
               "ms": res.get("ms")}
    if res.get("detail"):
        payload["detail"] = res["detail"]
    if getattr(args, "json", False):
        print(json.dumps(payload, indent=2))
    elif res.get("kind") == "ok":
        print("GitHub Copilot: %d model(s) catalogued (%s)"
              % (added, "auto-only plan" if res.get("auto_only_plan")
                 else "full plan"))
    else:
        print("GitHub Copilot probe: %s%s"
              % (res.get("kind"), " (%s)" % res["detail"]
                 if res.get("detail") else ""))
    return 0


OPEN_NET_PROBE_TTL_SECONDS = 6 * 3600
_OPEN_NET_REFRESH_AT = {"at": 0.0}
_OPEN_NET_CHECK_AT = {"at": 0.0}
OPEN_NET_CHECK_INTERVAL_SECONDS = 300.0


def _probe_fetched_epoch(fetched):
    if not isinstance(fetched, str) or not fetched:
        return None
    try:
        dt = datetime.fromisoformat(fetched)
    except (TypeError, ValueError):
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=PACIFIC)
    return dt.timestamp()


def open_net_probe_age_seconds(now=None):
    """Seconds since the last saved open-net probe, or None when never run."""
    probe = load_json(OPEN_NET_PROBE_PATH, {})
    fetched = _probe_fetched_epoch(
        probe.get("fetched") if isinstance(probe, dict) else None)
    if fetched is None:
        return None
    return max(0.0, (time.time() if now is None else now) - fetched)


def open_net_probe_stale(max_age_seconds=OPEN_NET_PROBE_TTL_SECONDS, now=None):
    age = open_net_probe_age_seconds(now=now)
    return age is None or age > max_age_seconds


def probe_all_open_net(reg, timeout=4):
    results = {}
    for ep in open_net_endpoints(reg):
        results[ep["id"]] = probe_open_network(
            ep, timeout=max(1, int(timeout)))
        time.sleep(0.3)
    return results


def refresh_open_net_catalog(timeout=4, results=None):
    """Re-probe every endpoint and refresh the stored catalog/overlay."""
    reg = load_registry_strict()
    results = results if results is not None else probe_all_open_net(reg, timeout)
    with state_lock():
        save_json(OPEN_NET_PROBE_PATH, {"fetched": now_iso(), "results": results})
    for ep in open_net_endpoints(reg):
        res = results.get(ep["id"]) or {}
        ep["last_probe"] = {"kind": res.get("kind"),
                            "models": len(res.get("models", [])),
                            "ms": res.get("ms"), "at": pacific_today()}
    # merge_open_networks refreshes existing entries in place, so a TTL refresh
    # never drops history that a previous probe accumulated.
    added = merge_open_networks(reg, results)
    with state_lock():
        overlay = load_discovery_overlay()
        overlay.setdefault("providers", {})["open-net"] = reg.get("open-net") or {}
        overlay["updated"] = pacific_today()
        save_discovery_overlay(overlay)
    return results, added


def refresh_open_net_if_stale(max_age_seconds=OPEN_NET_PROBE_TTL_SECONDS,
                              timeout=4):
    """Opportunistic TTL re-probe for long-lived callers (queue runner idle).

    Returns None when nothing was due, else the probe summary. Never raises:
    provider endpoints being down must not take the caller down with them."""
    if sensitive_mode() or not open_net_enabled():
        return None
    now = time.time()
    if now - _OPEN_NET_REFRESH_AT["at"] < min(60.0, max_age_seconds):
        return None
    if not open_net_probe_stale(max_age_seconds, now=now):
        return None
    _OPEN_NET_REFRESH_AT["at"] = now
    try:
        reg = load_registry_strict()
        if not any(_open_net_key(ep) for ep in open_net_endpoints(reg)):
            return None
        results, added = refresh_open_net_catalog(timeout=timeout)
        return {"fetched": now_iso(),
                "reachable": sorted(k for k, v in results.items()
                                    if v.get("kind") == "ok"),
                "added": len(added)}
    except Exception:  # noqa: BLE001 - best-effort re-evaluation
        return None


def schedule_open_net_refresh_if_stale(
        max_age_seconds=OPEN_NET_PROBE_TTL_SECONDS, timeout=4):
    """Kick off a TTL re-probe on a daemon thread (off the critical path).

    Long-lived runners call this while idle so provider metadata is
    re-evaluated regularly without stalling job claims on dead endpoints."""
    if sensitive_mode() or not open_net_enabled():
        return False
    now = time.time()
    if now - _OPEN_NET_REFRESH_AT["at"] < min(60.0, max_age_seconds):
        return False
    # The probe file carries every model's metadata (hundreds of KB); the idle
    # runner polls frequently, so read it only every few minutes.
    if now - _OPEN_NET_CHECK_AT["at"] < OPEN_NET_CHECK_INTERVAL_SECONDS:
        return False
    _OPEN_NET_CHECK_AT["at"] = now
    if not open_net_probe_stale(max_age_seconds, now=now):
        return False
    _OPEN_NET_REFRESH_AT["at"] = now

    def _run():
        try:
            reg = load_registry_strict()
            if not any(_open_net_key(ep) for ep in open_net_endpoints(reg)):
                return
            refresh_open_net_catalog(timeout=timeout)
        except Exception:  # noqa: BLE001 - best-effort re-evaluation
            return

    threading.Thread(target=_run, name="open-net-refresh", daemon=True).start()
    return True


def cmd_probe_open_net(args):
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; open-network probing is blocked")
    reg = load_registry_strict()
    if getattr(args, "if_stale", None) is not None \
            and not open_net_probe_stale(float(args.if_stale)):
        payload = {"probed": 0, "skipped": "fresh",
                   "age_s": round(open_net_probe_age_seconds() or 0.0, 1)}
        if getattr(args, "json", False):
            print(json.dumps(payload, indent=2))
        else:
            print("open-net probe is fresh (%.0fs old); skipped" % payload["age_s"])
        return 0
    results = probe_all_open_net(reg, timeout=max(1, int(getattr(args, "timeout", 4))))
    with state_lock():
        save_json(OPEN_NET_PROBE_PATH, {"fetched": now_iso(), "results": results})
    added = []
    if getattr(args, "update_registry", False):
        for ep in open_net_endpoints(reg):
            res = results.get(ep["id"]) or {}
            ep["last_probe"] = {"kind": res.get("kind"),
                                "models": len(res.get("models", [])),
                                "ms": res.get("ms"), "at": pacific_today()}
        added = merge_open_networks(reg, results)
        with state_lock():
            overlay = load_discovery_overlay()
            overlay.setdefault("providers", {})["open-net"] = reg.get("open-net") or {}
            overlay["updated"] = pacific_today()
            save_discovery_overlay(overlay)
    payload = {"probed": len(results),
               "summary": {k: {"kind": v["kind"],
                               "models": len(v.get("models", [])),
                               "ms": v.get("ms")}
                           for k, v in results.items()},
               "added": added}
    if getattr(args, "json", False):
        print(json.dumps(payload, indent=2))
    else:
        for k, v in payload["summary"].items():
            print("%-12s %-12s %3d models  %5sms" % (k, v["kind"], v["models"], v.get("ms") or 0))
        if added:
            print("added %d models to open-net" % len(added))
    return 0


def _endpoint_origin(url):
    """(scheme, host, port) with default ports filled in; used to match a
    discovered endpoint to its configured server without comparing paths."""
    parsed = urllib.parse.urlparse((url or "").strip())
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    try:
        port = parsed.port
    except ValueError:
        port = None
    if port is None and scheme == "http":
        port = 80
    elif port is None and scheme == "https":
        port = 443
    return (scheme, host, port)


def _host_is_private_or_loopback(host):
    host = (host or "").strip().lower()
    if not host:
        return False
    if host in ("localhost", "::1") or host.startswith("127."):
        return True
    if host.endswith(".local") or host.endswith(".lan"):
        return True
    parts = host.split(".")
    if len(parts) != 4:
        return False
    try:
        a, b, _, _ = (int(p) for p in parts)
    except ValueError:
        return False
    return a == 10 or (a == 192 and b == 168) or (a == 172 and 16 <= b <= 31)


def _discovery_key_for_base(base_url):
    """Resolve the configured bearer key for an endpoint origin.

    Matches llama-swap servers (tunnel or LAN base) first, then open-network
    endpoints. Returns (key_or_None, source_label). The key is never logged."""
    origin = _endpoint_origin(base_url)
    if not origin[1]:
        return (None, "none")
    for server in _llamaswap_servers():
        for url in _llamaswap_url_candidates(server):
            if _endpoint_origin(url) == origin:
                sid = (server.get("id") or "").strip() or "server"
                return (_llamaswap_key(server), "llamaswap_keys.%s" % sid)
    try:
        reg = load_registry_strict()
    except SystemExit:
        return (None, "none")
    for endpoint in open_net_endpoints(reg):
        if _endpoint_origin(endpoint.get("base_url")) == origin:
            eid = (endpoint.get("id") or "").strip() or "endpoint"
            return (_open_net_key(endpoint) or None, "open_net_keys.%s" % eid)
    return (None, "none")


_LEGACY_MODELS_PATHS = {
    # GitHub Models retired on 2026-07-30; keep its historical catalogue path
    # so old configs still get a reachable answer instead of a false 404.
    "models.github.ai": "/catalog/models",
}


def _models_path_for_base(base):
    """Catalogue path a registry endpoint declares, when it is not the default.

    Most OpenAI-compatible servers expose ``/v1/models``; DeepInfra exposes
    rich metadata at ``/v1/openai/models?filter=with_meta``, and legacy GitHub
    Models configs declared ``/catalog/models``.
    """
    try:
        reg = load_registry_strict()
    except SystemExit:
        return None
    origin = _endpoint_origin(base)
    for endpoint in open_net_endpoints(reg):
        if _endpoint_origin(endpoint.get("base_url")) == origin:
            path = str(endpoint.get("models_path") or "").strip()
            return path or None
    host = (urllib.parse.urlparse(base or "").hostname or "").lower()
    return _LEGACY_MODELS_PATHS.get(host)


def _probe_models_url(base, models_path=None):
    """Catalogue URL for an OpenAI-compatible base."""
    text = (base or "").strip().rstrip("/")
    if models_path:
        parsed = urllib.parse.urlparse(text)
        if parsed.scheme and parsed.netloc:
            return "%s://%s%s" % (parsed.scheme, parsed.netloc,
                                  models_path if models_path.startswith("/")
                                  else "/" + models_path)
    if text.endswith("/models"):
        return text
    if text.endswith("/v1") or text.endswith("/inference") \
            or text.endswith("/openai") or re.search(r"/v\d+/.+$", text):
        return text + "/models"
    return text + "/v1/models"


def probe_endpoint_with_key(base_url, timeout=4):
    """Probe one OpenAI-compatible endpoint with its configured key.

    This is the same free /models GET the LAN scan performs, but it attaches
    the bearer key when the origin belongs to a configured llama-swap server
    or open-network endpoint. Redirects are refused so a key cannot be
    forwarded to another host. The key itself is never returned."""
    base = (base_url or "").strip()
    parsed = urllib.parse.urlparse(base)
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    result = {"base_url": base, "status": -1, "kind": "invalid_url",
              "models": [], "key_source": "none", "auth": "none", "ms": 0}
    if scheme not in ("http", "https") or not host:
        return result
    if scheme == "http" and not _host_is_private_or_loopback(host):
        result["kind"] = "insecure_url"
        result["detail"] = "http is allowed only for loopback and private hosts"
        return result
    key, source = _discovery_key_for_base(base)
    result["key_source"] = source
    if key:
        result["auth"] = "bearer"
    headers = {"User-Agent": "cowcat.ai-Dispatcher/0.9.0"}
    if key:
        headers["Authorization"] = "Bearer " + key
    models_url = _probe_models_url(base, _models_path_for_base(base))
    req = urllib.request.Request(models_url, headers=headers)
    t0 = time.time()
    try:
        with _NO_REDIRECT_OPENER.open(req, timeout=timeout) as resp:
            payload = resp.read(1_500_000).decode("utf-8", "replace")
        try:
            data = json.loads(payload)
        except ValueError:
            # Some providers answer 200 with a plain-text health body and expose
            # no catalogue at all. The endpoint is reachable; say so instead of
            # reporting it as dead.
            result.update({"status": resp.status, "kind": "no_catalogue",
                           "models": [],
                           "detail": "no JSON model catalogue at %s" % models_url,
                           "ms": int((time.time() - t0) * 1000)})
            return result
        rows = [m for m in ((data.get("data") if isinstance(data, dict) else None) or [])
                if isinstance(m, dict) and m.get("id")]
        models = sorted({str(m["id"]) for m in rows})
        result.update({"status": resp.status, "kind": "ok" if models else "empty",
                       "models": models,
                       "ms": int((time.time() - t0) * 1000)})
    except urllib.error.HTTPError as e:
        if e.code in (301, 302, 303, 307, 308):
            kind = "redirect"
        else:
            kind = "auth" if e.code in (401, 403) else "http_%d" % e.code
        result.update({"status": e.code, "kind": kind,
                       "ms": int((time.time() - t0) * 1000)})
    except Exception as e:  # noqa: BLE001 - DNS/TLS/timeout are all expected
        kind = "timeout" if "timed out" in str(e).lower() else "unreachable"
        # Detail may mention the URL but never the key (it is only in a header).
        result.update({"kind": kind, "ms": int((time.time() - t0) * 1000),
                       "detail": str(e)[:120]})
    return result


def list_keys_snapshot(reveal=False):
    """Every provider key with its source. Values are omitted unless
    ``reveal`` is true, so a plain listing never carries secrets."""
    cfg = load_json(CONFIG_PATH, {}) or {}
    entries = []

    def add(pid, name, category, env_var, env_value, cfg_value):
        value = (env_value or cfg_value or "").strip()
        if env_value:
            source = "env"
        elif cfg_value:
            source = "config"
        else:
            source = "none"
        entry = {"id": pid, "name": name, "category": category,
                 "configured": bool(value), "source": source}
        if env_var:
            entry["env_var"] = env_var
        if reveal and value:
            entry["value"] = value
        entries.append(entry)

    gem_env = (os.environ.get("GEMINI_API_KEY") or "").strip()
    gem_cfg = str(cfg.get("api_key") or "").strip()
    add("gemini", "Google Gemini", "gemini", "GEMINI_API_KEY",
        gem_env, gem_cfg)

    try:
        reg = load_registry_strict()
    except SystemExit:
        reg = {}
    open_cfg = cfg.get("open_net_keys") or {}
    for ep in open_net_endpoints(reg):
        eid = str(ep.get("id") or "").strip()
        if not eid:
            continue
        env_name = (ep.get("key_env") or "").strip()
        env_val = (os.environ.get(env_name) or "").strip() if env_name else ""
        cfg_val = str(open_cfg.get(eid) or "").strip()
        add(eid, str(ep.get("name") or eid), "open_net", env_name,
            env_val, cfg_val)

    ll_cfg = _llamaswap_config()
    ll_keys = ll_cfg.get("llamaswap_keys") or {}
    for server in _llamaswap_servers():
        sid = str(server.get("id") or "").strip()
        if not sid:
            continue
        env_name = (server.get("key_env") or "").strip()
        env_val = (os.environ.get(env_name) or "").strip() if env_name else ""
        cfg_val = str(ll_keys.get(sid) or "").strip()
        add(sid, sid, "llamaswap", env_name, env_val, cfg_val)

    lm_env = (os.environ.get("LMSTUDIO_API_KEY") or "").strip()
    add("lmstudio", "LM Studio", "local", "LMSTUDIO_API_KEY", lm_env, "")

    return {"schema": 1, "config_path": CONFIG_PATH, "providers": entries}


def scan_keys_snapshot():
    """Presence-only snapshot of the keys a scan can use. No secrets."""
    key = load_api_key()
    if (os.environ.get("GEMINI_API_KEY") or "").strip():
        gemini_source = "env"
    elif key:
        gemini_source = "config"
    else:
        gemini_source = "none"
    servers = []
    for server in _llamaswap_servers():
        sid = (server.get("id") or "").strip()
        if not sid:
            continue
        servers.append({"id": sid,
                        "urls": _llamaswap_url_candidates(server),
                        "has_key": bool(_llamaswap_key(server))})
    endpoints = []
    try:
        reg = load_registry_strict()
        for endpoint in open_net_endpoints(reg):
            endpoints.append({"id": endpoint.get("id"),
                              "base_url": endpoint.get("base_url"),
                              "has_key": bool(_open_net_key(endpoint))})
    except SystemExit:
        endpoints = []
    return {"schema": 1,
            "gemini": {"configured": bool(key), "source": gemini_source},
            "llamaswap": {"servers": servers},
            "open_net": {"enabled": bool(open_net_enabled()),
                         "endpoints": endpoints}}


def endpoint_key_for(base_url):
    """Deliberate key read for the app's remote-workspace HTTP client."""
    key, source = _discovery_key_for_base(base_url)
    return {"found": bool(key), "key": key if key else None, "source": source}


def cmd_scan_keys(args):
    payload = scan_keys_snapshot()
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        gem = payload["gemini"]
        servers = payload["llamaswap"]["servers"]
        eps = payload["open_net"]["endpoints"]
        print("Gemini key: %s (%s) · llama-swap servers: %d (%d keyed) · "
              "open-net: %s (%d/%d keyed)"
              % ("yes" if gem["configured"] else "no", gem["source"],
                 len(servers), sum(1 for s in servers if s["has_key"]),
                 "on" if payload["open_net"]["enabled"] else "off",
                 sum(1 for e in eps if e["has_key"]), len(eps)))
    return 0


def cmd_probe_endpoint(args):
    payload = probe_endpoint_with_key(args.url, timeout=args.timeout)
    if args.json:
        print(json.dumps(payload, indent=2))
    else:
        print("%s %s (%s, auth=%s, %d models, %dms)"
              % (payload["base_url"], payload["kind"], payload["key_source"],
                 payload["auth"], len(payload["models"]), payload["ms"]))
    return 0


def cmd_endpoint_key(args):
    payload = endpoint_key_for(args.url)
    if args.json:
        print(json.dumps(payload))
    else:
        print(payload["key"] or "")
    return 0


def _probe_cloud_model(entry, timeout=20):
    """One-token completion through the local LM Studio server. Cloud model
    IDs are session-managed, so only a real call can prove the ID is current."""
    api_model = entry.get("api_model") or (entry.get("id") or "").split(":", 1)[-1]
    body = {"model": api_model, "stream": False, "max_tokens": 1,
            "messages": [{"role": "user", "content": "hi"}]}
    headers = {"Content-Type": "application/json"}
    key = os.environ.get("LMSTUDIO_API_KEY")
    if key:
        headers["Authorization"] = "Bearer " + key
    req = urllib.request.Request(
        _lmstudio_base() + "/chat/completions",
        data=json.dumps(body).encode("utf-8"), headers=headers)
    try:
        with _http_open(req, timeout) as resp:
            resp.read()
        return {"kind": "ok", "status": 200}
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            detail = e.read().decode("utf-8", "replace")[:200]
        except Exception:  # noqa: BLE001
            pass
        lowered = detail.lower()
        kind = "not_found" if ("model_not_found" in detail
                                or "invalid model identifier" in lowered
                                or e.code == 404) \
            else "auth" if e.code in (401, 403) else "http_%d" % e.code
        return {"kind": kind, "status": e.code, "detail": detail}
    except Exception as e:  # noqa: BLE001
        kind = "timeout" if "timed out" in str(e).lower() else "unreachable"
        return {"kind": kind, "status": -1, "detail": str(e)[:120]}


def cmd_sync_local(args):
    """Refresh the local/LM Link inventory overlay from `lms`."""
    result = sync_local_inventory(force=getattr(args, "force", False))
    result["inventory"] = LOCAL_INVENTORY_PATH
    if getattr(args, "json", False):
        print(json.dumps(result, indent=2))
    else:
        print("local inventory: %d models (%s)"
              % (result.get("count", 0),
                 "changed" if result.get("changed") else "unchanged"))
    return 0


def cmd_link(args):
    """Examine the LM Link clients and the remote cloud LM hosts."""
    snapshot = link_clients(force=True)
    reg = load_registry_strict()
    cloud = reg.get("lmstudio-cloud") or {}
    cloud_models = [m for m in (cloud.get("models") or []) if isinstance(m, dict)]
    cloud_retired = cloud.get("retired") or []
    probe = load_json(os.path.join(STATE_DIR, "cloud_probe.json"), {})
    probe_results = probe.get("results") or {}
    cloud_ids = [m.get("id") for m in cloud_models]
    out = {
        "schema": 1,
        "lm_link": snapshot,
        "remote_cloud_lm": {
            "provider": "lmstudio-cloud",
            "models": cloud_ids,
            "retired": len(cloud_retired),
            "last_probe": probe.get("fetched"),
            "probe_kinds": {k: (v or {}).get("kind")
                            for k, v in probe_results.items()},
            "note": cloud.get("note"),
        },
    }
    if getattr(args, "json", False):
        print(json.dumps(out, indent=2))
        return 0
    print("LM Link - this device: %s (%s)"
          % (snapshot.get("deviceName") or "?",
             snapshot.get("deviceIdentifier") or "?"))
    for _ident, peer in sorted((snapshot.get("peers") or {}).items()):
        print("  %-22s %-12s connected=%-5s loaded=%d"
              % (peer.get("deviceName") or "?",
                 peer.get("status") or "?",
                 "yes" if peer.get("connected") else "no",
                 len(peer.get("loadedModels") or [])))
    if snapshot.get("issues"):
        print("  issues: %s" % snapshot["issues"])
    print("Active clients: %d" % len(active_device_ids() or set()))
    print("Remote cloud LM (lmstudio-cloud): %d model(s), %d retired"
          % (len(cloud_ids), len(cloud_retired)))
    for mid in cloud_ids:
        print("  %-40s %s"
              % (mid, out["remote_cloud_lm"]["probe_kinds"].get(mid, "(unprobed)")))
    return 0


def cmd_refresh(args):
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; network model refresh is blocked")
    key = load_api_key()
    if not key:
        fail(EXIT_FAIL, "api_key", "No Gemini API key.")
    try:
        models = _fetch_all_models(key)
    except Exception as e:  # noqa: BLE001
        print(json.dumps({"error": "refresh_failed", "detail": str(e)}), file=sys.stderr)
        return 1
    with state_lock():
        save_json(GEMINI_CACHE_PATH, {"fetched": now_iso(),
                                      "count": len(models), "models": models})
    result = {"refreshed": len(models), "fetched": now_iso()}
    probes = {}
    if getattr(args, "probe", False):
        # Bounded probe phase. A long model list plus a 45 s per-attempt timeout
        # made `refresh --probe` look hung: minutes of silence, no output, and
        # no way to tell progress from a wedged socket.
        budget = float(getattr(args, "probe_budget", 120.0) or 0.0)
        per_timeout = float(getattr(args, "probe_timeout", 20.0) or 20.0)
        deadline = time.monotonic() + budget if budget > 0 else None
        eligible = [m["name"] for m in models
                    if "generateContent" in (m.get("supportedGenerationMethods") or [])
                    and _registry_eligible(m["name"])]
        skipped = 0
        for name in eligible:
            if deadline is not None and time.monotonic() >= deadline:
                probes[name] = {"status": -1, "kind": "skipped_budget",
                                "detail": "probe budget %gs exhausted" % budget}
                skipped += 1
                continue
            probe = _probe_gemini_model(name, key, timeout=per_timeout)
            probes[name] = probe
            print("probe %s -> %s" % (name, probe.get("kind")), file=sys.stderr)
            time.sleep(1.0)  # stay well under free-tier per-minute limits
        if skipped:
            result["probe_skipped"] = skipped
        with state_lock():
            save_json(PROBE_CACHE_PATH, {"fetched": now_iso(), "results": probes})
        result["probed"] = {n: p["kind"] for n, p in probes.items()}
    if getattr(args, "probe_cloud", False):
        cloud = ((load_registry_strict().get("lmstudio-cloud") or {})
                 .get("models") or [])
        cloud_probes = {}
        for m in cloud:
            cloud_probes[m.get("id") or ""] = _probe_cloud_model(m)
            time.sleep(0.4)
        result["cloud"] = {k: v["kind"] for k, v in cloud_probes.items()}
        with state_lock():
            save_json(os.path.join(STATE_DIR, "cloud_probe.json"),
                      {"fetched": now_iso(), "results": cloud_probes})
        if getattr(args, "update_registry", False) and not getattr(args, "dry_run", False):
            reg = load_registry_strict()
            prov = reg.get("lmstudio-cloud") or {}
            kept = [m for m in (prov.get("models") or [])
                    if (cloud_probes.get(m.get("id") or "") or {}).get("kind") != "not_found"]
            retired = list(prov.get("retired") or [])
            retired += [{"id": m.get("id"), "removed": pacific_today()}
                        for m in (prov.get("models") or [])
                        if (cloud_probes.get(m.get("id") or "") or {}).get("kind") == "not_found"]
            removed_count = len(prov.get("models") or []) - len(kept)
            if removed_count:
                overlay = load_discovery_overlay()
                overlay.setdefault("providers", {})["lmstudio-cloud"] = {
                    "models": kept, "retired": retired[-100:]}
                overlay["updated"] = pacific_today()
                save_discovery_overlay(overlay)
            result["cloud_retired"] = removed_count
    if getattr(args, "update_registry", False):
        result["registry"] = _merge_registry(
            models, probes,
            assist=getattr(args, "assist_model", None), key=key,
            dry_run=getattr(args, "dry_run", False))
    if getattr(args, "json", False):
        print(json.dumps(result, indent=2))
    else:
        print("refreshed: %d Gemini models cached to state/gemini_models.json"
              % len(models))
        if "probed" in result:
            ok = sum(1 for v in result["probed"].values() if v == "ok")
            print("probed: %d models (%d ok)" % (len(result["probed"]), ok))
        if "registry" in result:
            r = result["registry"]
            print("registry: +%d added, -%d removed, %d unchanged, %d assisted"
                  % (len(r["added"]), len(r["removed"]),
                     r["unchanged"], r["assisted"]))
    return 0


def _fitness_known_ids():
    """Canonical model ids the current registry can route, with the local,
    llama-swap and discovered catalogs merged. None when the registry is
    unavailable so a prune pass is skipped instead of risking live history."""
    try:
        reg = load_registry_strict()
    except SystemExit:
        return None
    known = set()
    for prov in ("gemini", "lmstudio-cloud", "lmstudio-local", "open-net",
                 "llamaswap", "copilot"):
        for m in (reg.get(prov) or {}).get("models", []) or []:
            if not isinstance(m, dict):
                continue
            for key in ("id", "name", "api_model"):
                value = m.get(key)
                if value:
                    known.add(canonical_model(value))
    return known


def _fitness_newest_event(entry):
    newest = None
    for ev in (entry or {}).get("events") or []:
        if not isinstance(ev, dict):
            continue
        try:
            ts = datetime.fromisoformat(ev.get("ts", ""))
        except (TypeError, ValueError):
            continue
        if newest is None or ts > newest:
            newest = ts
    return newest


COMPACT_STAMP_PATH = os.path.join(STATE_DIR, "compact.stamp")
# Auto-compaction runs at most this often from the idle runner / peers watcher,
# so stale tasks and reservations stay bounded without a manual CLI call.
AUTO_COMPACT_SECONDS = 6 * 3600
_AUTO_COMPACT_CHECK_AT = {"at": 0.0}
AUTO_COMPACT_CHECK_SECONDS = 60


def _compact_plan(task_days, keep_days, dry_run=False):
    """Expire/archive stale dispatcher state; returns the plan counts.

    Shared by the manual `compact` command and `auto_compact_if_due`. Takes
    the state lock itself."""
    now = datetime.now(PACIFIC)
    task_cut = now - timedelta(days=task_days)
    res_cut = now - timedelta(days=keep_days)
    plan = {"reservations_unknown": 0, "reservations_removed": 0,
            "tasks_expired": 0, "tasks_removed": 0,
            "call_times_pruned": 0, "decisions_truncated": 0,
            "cache_removed": 0, "idempotency_removed": 0,
            "fitness_removed": 0}
    # Resolve the registry before taking the state lock: the registry read
    # touches overlays and link inventory and must never extend the lock.
    fitness_known = _fitness_known_ids()
    with state_lock():
        st = load_state()
        rf = load_reservations()
        tasks = load_tasks()
        idem = load_idem()
        plan["reservations_unknown"] = reconcile_stale_reservations(rf, now)
        for rid, item in list(rf["items"].items()):
            if item.get("status") in ("succeeded", "failed", "unknown"):
                fin = item.get("finished") or item.get("started") or ""
                try:
                    if datetime.fromisoformat(fin) < res_cut:
                        del rf["items"][rid]
                        plan["reservations_removed"] += 1
                except (TypeError, ValueError):
                    pass
        for tid, t in list(tasks["tasks"].items()):
            try:
                started = datetime.fromisoformat(t.get("started", ""))
            except (TypeError, ValueError):
                started = now
            if t.get("status") == "open":
                expired = started < task_cut
                lease = t.get("lease_expires")
                if lease:
                    try:
                        expired = expired or datetime.fromisoformat(lease) < now
                    except (TypeError, ValueError):
                        pass
                if expired:
                    t["status"] = "expired"
                    t["finished"] = now.isoformat()
                    plan["tasks_expired"] += 1
            elif started < task_cut:
                del tasks["tasks"][tid]
                plan["tasks_removed"] += 1
        for day in st.get("days", {}).values():
            for fe in day.get("families", {}).values():
                before = len(fe.get("call_times", []))
                prune_call_times(fe)
                plan["call_times_pruned"] += before - len(fe.get("call_times", []))
            decs = day.get("decisions")
            if isinstance(decs, list) and len(decs) > 50:
                plan["decisions_truncated"] += len(decs) - 50
                day["decisions"] = decs[-50:]
        for key, item in list(idem.get("items", {}).items()):
            try:
                aged = datetime.fromisoformat(item.get("ts", "")) < res_cut
            except (TypeError, ValueError):
                aged = False
            if aged:
                del idem["items"][key]
                plan["idempotency_removed"] += 1
        if os.path.isdir(CACHE_DIR):
            for name in os.listdir(CACHE_DIR):
                if not name.endswith(".json"):
                    continue
                path = os.path.join(CACHE_DIR, name)
                try:
                    if datetime.fromtimestamp(os.path.getmtime(path), PACIFIC) < res_cut:
                        if not dry_run:
                            os.remove(path)
                        plan["cache_removed"] += 1
                except OSError:
                    pass
        # Fitness entries for models the registry can no longer route are dead
        # weight (retired gemini-2.5-*, removed llama-swap models, ...). Keep
        # anything with a recent event in case a model is only temporarily
        # offline. A missing/corrupt registry skips the prune.
        fit = fitness_load()
        if fitness_known is not None and isinstance(fit.get("models"), dict):
            recent_cut = now - timedelta(days=max(keep_days, 7))
            for mid, entry in list(fit["models"].items()):
                if canonical_model(mid) in fitness_known:
                    continue
                newest = _fitness_newest_event(entry)
                if newest is not None and newest >= recent_cut:
                    continue
                del fit["models"][mid]
                plan["fitness_removed"] += 1
        if not dry_run:
            save_json(STATE_PATH, st)
            save_reservations(rf)
            save_tasks(tasks)
            save_idem(idem)
            if plan["fitness_removed"]:
                save_json(FITNESS_PATH, fit)
    return plan


def auto_compact_if_due(log=None):
    """Expire stale tasks/reservations when due (idle-runner hook).

    `compact` was manual-only, so abandoned research leases and stale
    reservations accumulated until someone ran the CLI. Runs at most once per
    AUTO_COMPACT_SECONDS; the stamp makes the interval survive restarts.
    Failures are swallowed: housekeeping must never take a long-lived runner or
    watcher down. Returns the plan when a pass ran, else None.
    """
    try:
        last = os.path.getmtime(COMPACT_STAMP_PATH)
    except OSError:
        last = 0.0
    if time.time() - last < AUTO_COMPACT_SECONDS:
        return None
    try:
        plan = _compact_plan(30, 7)
    except Exception as exc:  # noqa: BLE001 - housekeeping is best-effort
        if log:
            try:
                log("auto-compact skipped: %s" % exc)
            except Exception:  # noqa: BLE001
                pass
        return None
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        with open(COMPACT_STAMP_PATH, "w", encoding="utf-8") as fh:
            fh.write(now_iso() + "\n")
    except OSError:
        pass
    if log and any(plan.values()):
        try:
            log("auto-compact: " + ", ".join(
                "%s=%d" % (k.replace("_", " "), v)
                for k, v in plan.items() if v))
        except Exception:  # noqa: BLE001
            pass
    return plan


def schedule_compact_if_due(log=None):
    """Idle-loop throttle for auto_compact_if_due: stat the stamp once a
    minute, not on every tick."""
    now = time.time()
    if now - _AUTO_COMPACT_CHECK_AT["at"] < AUTO_COMPACT_CHECK_SECONDS:
        return None
    _AUTO_COMPACT_CHECK_AT["at"] = now
    return auto_compact_if_due(log)


def cmd_compact(args):
    plan = _compact_plan(args.task_days, args.keep_days, dry_run=args.dry_run)
    print("Compaction plan%s:" % (" (dry-run — nothing written)" if args.dry_run else ""))
    for k, v in plan.items():
        print("  %-24s %d" % (k.replace("_", " "), v))
    return 0


def cmd_http(args):
    """Narrow Gemini API proxy used by the optional managed research adapter.

    This keeps the key in Python but deliberately does not reserve quota or
    price the interaction: the managed endpoint has its own provider billing.
    """
    if sensitive_mode():
        fail(EXIT_POLICY, "privacy_domain",
             "sensitive mode is on; managed research network calls are blocked")
    key = load_api_key()
    if not key:
        fail(EXIT_FAIL, "api_key", "No Gemini API key.")
    path = (args.path or "").lstrip("/")
    if not path.startswith("v1beta/") or "://" in path or ".." in path:
        fail(EXIT_POLICY, "path", "path must start with v1beta/ and stay on the API host")
    data = None
    if args.body_file:
        try:
            with open(args.body_file, "rb") as f:
                data = f.read()
        except OSError as e:
            fail(EXIT_FAIL, "body_file", str(e))
    req = urllib.request.Request(
        "https://generativelanguage.googleapis.com/" + path,
        data=data, method=args.method,
        headers={"Content-Type": "application/json", "x-goog-api-key": key})
    try:
        with _http_open(req, args.timeout) as resp:
            body = resp.read()
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", errors="replace")[:2000]
        fail(EXIT_FAIL, "http_%d" % e.code, detail)
    except Exception as e:  # noqa: BLE001
        fail(EXIT_FAIL, "network", str(e))
    sys.stdout.buffer.write(body)
    sys.stdout.buffer.flush()
    return 0



# ---------- durable concurrent queue ----------

def _queue_dirs():
    for d in (STATE_DIR, QUEUE_DIR, QUEUE_JOBS_DIR, QUEUE_BODIES_DIR):
        os.makedirs(d, exist_ok=True)
    # Repair legacy permissions once per process, not on every heartbeat/save.
    if getattr(_queue_dirs, "_repaired", False):
        return
    # Queue bodies carry prompt text: owner-only dirs, never world-readable.
    for d in (STATE_DIR, QUEUE_DIR, QUEUE_JOBS_DIR, QUEUE_BODIES_DIR):
        try:
            os.chmod(d, 0o700)
        except OSError:
            pass
    # Repair files created by older builds that predate _write_private.
    try:
        for name in os.listdir(QUEUE_BODIES_DIR):
            os.chmod(os.path.join(QUEUE_BODIES_DIR, name), 0o600)
    except OSError:
        pass
    for extra in (QUEUE_LOCK_PATH, os.path.join(STATE_DIR, ".lock"),
                  os.path.join(QUEUE_DIR, "runner.log")):
        try:
            if os.path.exists(extra):
                os.chmod(extra, 0o600)
        except OSError:
            pass
    _queue_dirs._repaired = True


def _write_private(path, text):
    """Write a file owner-only (0600) from creation."""
    fd = os.open(path, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)


_QUEUE_ID_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")


def valid_queue_id(job_id):
    """True when `job_id` is a safe bare filename for a queue job record.

    Job ids arrive from CLI arguments and JSON files, and are joined into
    QUEUE_JOBS_DIR. Without this check `queue get --id ../../usage` reads an
    arbitrary JSON file (state/usage.json) and other commands could overwrite
    one via a crafted id.
    """
    return isinstance(job_id, str) and ".." not in job_id and bool(_QUEUE_ID_RE.match(job_id))


def _queue_path(job_id):
    if not valid_queue_id(job_id):
        raise ValueError("invalid queue job id")
    return os.path.join(QUEUE_JOBS_DIR, job_id + ".json")


def queue_load(job_id):
    if not valid_queue_id(job_id):
        return None
    return load_json(_queue_path(job_id), None)


def queue_save(job):
    job_id = job.get("id") if isinstance(job, dict) else None
    if not valid_queue_id(job_id):
        raise ValueError("invalid queue job id")
    _queue_dirs()
    save_json(_queue_path(job_id), job)


def queue_all():
    _queue_dirs()
    jobs = []
    for name in os.listdir(QUEUE_JOBS_DIR):
        if not name.endswith(".json"):
            continue
        job = load_json(os.path.join(QUEUE_JOBS_DIR, name), None)
        if isinstance(job, dict) and job.get("id"):
            jobs.append(job)
    jobs.sort(key=lambda j: (j.get("created", ""), j["id"]))
    return jobs


def _inbox_row_age(row, now):
    """Seconds since a hint was written; None when it cannot be dated."""
    stamp = _parse_aware(row.get("ts"))
    if stamp is None:
        return None
    return (now - stamp).total_seconds()


def _queue_inbox_trim(inbox, now=None):
    """Bound the completion inbox without dropping a completion silently.

    The old cap was a blind ``inbox[-1000:]`` slice: a burst of 1000 newer rows
    evicted older rows that were still unread, so a real completion could vanish
    before anyone collected it. This trims instead:

    * a hint whose job record is gone is dropped (read rows at once, unread rows
      after QUEUE_INBOX_ORPHAN_GRACE seconds, so an in-flight save is never
      raced). The job file is the durable floor, so such a row carries nothing.
    * read rows are capped at QUEUE_INBOX_READ_LIMIT.
    * unread rows keep the newest QUEUE_INBOX_LIMIT; anything dropped becomes
      one coalesced ``truncated`` row, so "you missed completions" survives as
      a signal rather than disappearing.

    Idempotent: trimming a trimmed inbox returns an equal list.
    """
    now = now or datetime.now(PACIFIC)
    rows = [r for r in inbox if isinstance(r, dict)]
    dropped_by_summary = 0
    summary_ts = None
    kept = []
    for row in rows:
        if row.get("state") == "truncated":
            try:
                dropped_by_summary += int(row.get("truncated") or 0)
            except (TypeError, ValueError):
                pass
            summary_ts = summary_ts or row.get("ts")
            continue
        job_id = row.get("job_id")
        if job_id and (not valid_queue_id(job_id)
                       or not os.path.exists(_queue_path(job_id))):
            if row.get("read"):
                continue
            age = _inbox_row_age(row, now)
            if age is None or age > QUEUE_INBOX_ORPHAN_GRACE:
                continue
        kept.append(row)
    read_rows = [r for r in kept if r.get("read")][-QUEUE_INBOX_READ_LIMIT:]
    unread_rows = [r for r in kept if not r.get("read")]
    if len(unread_rows) > QUEUE_INBOX_LIMIT:
        dropped_by_summary += len(unread_rows) - QUEUE_INBOX_LIMIT
        unread_rows = unread_rows[-QUEUE_INBOX_LIMIT:]
    bounded = read_rows + unread_rows
    bounded.sort(key=lambda r: r.get("ts") or "")
    if dropped_by_summary:
        bounded.insert(0, {"ts": summary_ts or now.isoformat(), "job_id": "",
                           "workspace": "", "state": "truncated",
                           "model": "", "error": None, "read": False,
                           "truncated": dropped_by_summary})
    return bounded


def _queue_retention_limits():
    """Retention defaults, overridable per node for tests or tighter policies."""
    days = QUEUE_RETENTION_DAYS
    cap = QUEUE_RETENTION_MAX_JOBS
    raw_days = os.environ.get("COWCAT_AI_QUEUE_RETENTION_DAYS")
    raw_cap = os.environ.get("COWCAT_AI_QUEUE_RETENTION_MAX_JOBS")
    for raw, attr in ((raw_days, "days"), (raw_cap, "cap")):
        if raw is None:
            continue
        try:
            value = max(0, int(float(raw)))
        except (TypeError, ValueError):
            continue
        if attr == "days":
            days = value
        else:
            cap = value
    return days, cap


def _queue_retention(log=None):
    """Prune terminal jobs past retention and beyond the hard cap, with bodies.

    Runs at runner startup: a node that is never hand-purged must still be
    bounded. Returns (jobs removed, body files removed).
    """
    days, cap = _queue_retention_limits()
    cutoff = time.time() - days * 86400 if days else None
    removed = bodies = 0
    with state_lock():
        terminal = []
        for job in queue_all():
            if job.get("status") not in ("succeeded", "failed", "cancelled"):
                continue
            parsed = _parse_aware(job.get("updated"))
            updated = parsed.timestamp() if parsed else 0
            terminal.append((updated, job))
        terminal.sort(key=lambda pair: pair[0])
        survivors = [pair for pair in terminal
                     if cutoff is None or pair[0] >= cutoff]
        if cap and len(survivors) > cap:
            survivors = survivors[len(survivors) - cap:]
        keep = {job["id"] for _, job in survivors}
        for _, job in terminal:
            if job["id"] in keep:
                continue
            for key in ("prompt_file", "body_file"):
                path = job.get(key)
                if not path:
                    continue
                try:
                    os.remove(path)
                    bodies += 1
                except OSError:
                    pass
            try:
                os.remove(_queue_path(job["id"]))
                removed += 1
            except OSError:
                pass
        if removed:
            save_json(QUEUE_INBOX_PATH,
                      _queue_inbox_trim(load_json(QUEUE_INBOX_PATH, [])))
        if log and removed:
            log("queue retention: removed %d terminal jobs (%d bodies), "
                "kept %d" % (removed, bodies, len(keep)))
    return removed, bodies


def _queue_terminal(job):
    return job.get("status") in ("succeeded", "failed", "cancelled")


def _queue_update(job_id, event=None, expected_pid=None, **fields):
    with state_lock():
        job = queue_load(job_id)
        if not job:
            return None
        if expected_pid is not None and job.get("pid") != expected_pid:
            # A worker whose pid no longer matches was requeued/superseded;
            # its write is stale and must not mutate the current job.
            return None
        before = job.get("status")
        job.update(fields)
        job["updated"] = now_iso()
        after = job.get("status")
        if event or before != after:
            job.setdefault("events", []).append({
                "ts": job["updated"], "state": after,
                "message": event or ("%s → %s" % (before, after)),
                "error": job.get("error"),
            })
        terminal_transition = (
            after in ("succeeded", "failed", "cancelled")
            and before not in ("succeeded", "failed", "cancelled"))
        if terminal_transition and isinstance(job.get("handoff"), dict):
            # Durable delivery floor: ready travels in the SAME save as the
            # terminal status, so a crash can never leave a terminal job
            # without it. The inbox hint below is only a derived convenience.
            handoff = job["handoff"]
            handoff["delivery_state"] = "ready"
            handoff.setdefault("events", []).append(
                {"ts": job["updated"], "kind": "ready"})
        queue_save(job)
        if terminal_transition:
            inbox = load_json(QUEUE_INBOX_PATH, [])
            inbox.append({"ts": job["updated"], "job_id": job_id,
                          "workspace": job.get("workspace", ""),
                          "state": after, "model": job.get("model", ""),
                          "error": job.get("error"), "read": False})
            save_json(QUEUE_INBOX_PATH, _queue_inbox_trim(inbox))
        return job


def queue_terminal(job_id, status, result=None, error=None, **extra):
    """The single terminal-transition helper: every path that ends a job
    (worker success/failure, cancellation, runner-restart exhaustion) funnels
    through the same transition logic so handoff delivery_state=ready is set
    atomically with the terminal status. Extra fields merge into the update."""
    fields = {"status": status, "finished": now_iso(), "error": error}
    if result is not None:
        fields["result"] = result
    fields.update(extra)
    return _queue_update(job_id, **fields)


def _capacity_key(reg, model):
    """Capacity bucket and limit for a model.

    A llama-swap server runs one model at a time on one slot, so every model on
    that server shares a single bucket. LM Studio can serve several parallel
    requests; its registry entry carries `max_concurrency`. Everything else is
    treated as one slot unless the entry says otherwise."""
    provider, entry = _registry_model(reg, model)
    entry = entry or {}
    limit = int(entry.get("max_concurrency") or 0)
    if provider == "llamaswap":
        server = str(entry.get("server") or entry.get("id") or "")
        entry_limit = max(1, limit or 1)
        # A server that runs more llama.cpp slots can declare it in
        # config.json (`llamaswap.servers[].max_concurrency`). Without the
        # override one slot is assumed, which is the safe default.
        cfg_server = _llamaswap_server_by_id(server) or {}
        try:
            override = int(cfg_server.get("max_concurrency") or 0)
        except (TypeError, ValueError):
            override = 0
        return "llamaswap:%s" % server, max(1, override or entry_limit)
    if provider == "lmstudio-local" or provider == "lmstudio-cloud":
        return ("model:%s" % canonical_model(model),
                max(1, limit or 4))
    return "model:%s" % canonical_model(model), max(1, limit or 1)


def _queue_claim():
    with state_lock():
        now = datetime.now(PACIFIC)
        reg = load_registry_strict()
        running = {}
        for job in queue_all():
            if job.get("status") == "running":
                key, _limit = _capacity_key(reg, job.get("model"))
                running[key] = running.get(key, 0) + 1
        jobs = []
        for job in queue_all():
            if job.get("status") != "queued":
                continue
            raw_run = (job.get("run_after") or "").strip()
            if not raw_run:
                ready = True   # legacy job: no hold recorded
            else:
                try:
                    parsed_run = datetime.fromisoformat(raw_run)
                except (TypeError, ValueError):
                    ready = False   # unreadable hold: never claim early
                else:
                    if parsed_run.tzinfo is None:
                        parsed_run = parsed_run.replace(tzinfo=PACIFIC)
                    ready = parsed_run <= now
            if ready:
                jobs.append(job)
        if not jobs:
            return None
        jobs.sort(key=lambda j: (0 if j.get("priority") == "high" else 1,
                                 j.get("created", "")))
        job = None
        for candidate in jobs:
            key, limit = _capacity_key(reg, candidate.get("model"))
            if running.get(key, 0) >= limit:
                continue   # that server or model is full; try the next job
            job = candidate
            break
        if job is None:
            return None
        job["status"] = "running"
        job["started"] = now_iso()
        job["heartbeat"] = now_iso()
        job["attempts"] = int(job.get("attempts", 0)) + 1
        if not job.get("timeout_explicit"):
            # A job submitted before the LAN/local timeout setting changed (or
            # under an older value) honors the runner's current default when it
            # is finally claimed.
            job["timeout"] = default_model_timeout(job.get("model"),
                                                   job.get("provider"),
                                                   job.get("family"))
        if "thinking_budget" not in job:
            # Legacy job submitted before the code-thinking rule: apply the
            # current default so queued code work also stops burning its
            # budget thinking.
            legacy_class = job_task_class(job)
            legacy_budget, legacy_explicit = resolve_thinking_budget(
                None, legacy_class)
            job["task_class"] = legacy_class
            job["thinking_budget"] = legacy_budget
            job["thinking_explicit"] = legacy_explicit
        if job.get("error"):
            # Remember the last failure for diagnostics, but a running job has
            # no current error: keeping it here made polls report a stale
            # first-hop failure while the replacement attempt was healthy.
            job["last_error"] = job["error"]
            job["error"] = None
        job["updated"] = now_iso()
        job.setdefault("events", []).append({
            "ts": job["updated"], "state": "running",
            "message": "worker %s claimed job (attempt %d)" %
                       (job.get("pid") or "worker", job["attempts"]),
            "error": None})
        queue_save(job)
        return job


def _queue_runner_alive():
    os.makedirs(QUEUE_DIR, exist_ok=True)
    fd = os.open(QUEUE_LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False
        except BlockingIOError:
            return True
    finally:
        os.close(fd)


def _queue_runner_attached_requested(attach=False):
    return bool(attach) or os.environ.get("COWCAT_AI_RUNNER_ATTACHED") == "1"


def _queue_ensure_runner(workers, attach=False):
    """Start a background queue runner unless one already holds the lock.

    Detaching (setsid) lets the runner outlive its caller, which is what the app
    wants. On macOS, though, Local Network permission follows the responsible
    process: once a runner is reparented to launchd it can reach the internet but
    never the LAN, so every llama-swap call fails with ENETUNREACH and the job
    fails over to a WAN model. Callers that need LAN models from a shell pass
    --attach-runner (or set COWCAT_AI_RUNNER_ATTACHED=1) to keep the runner in
    their session for as long as that session lives.
    """
    if _queue_runner_alive():
        return False
    attached = _queue_runner_attached_requested(attach)
    os.makedirs(QUEUE_DIR, exist_ok=True)
    log = open(QUEUE_LOG_PATH, "a", encoding="utf-8")
    try:
        subprocess.Popen(
            [sys.executable, "-B", os.path.abspath(__file__), "queue", "run",
             "--workers", str(max(1, workers)), "--idle-timeout", "120"],
            stdout=log, stderr=log, start_new_session=not attached,
            env=dict(os.environ, MODEL_ROUTER_WORKSPACE=workspace_label(),
                     COWCAT_AI_RUNNER_ATTACHED="1" if attached else "0"))
    finally:
        log.close()
    return True


def _queue_runner_lan_warning():
    """Why a detached runner is about to lose the LAN (macOS only)."""
    if sys.platform != "darwin" or not llamaswap_enabled():
        return None
    return ("queue runner started detached; on macOS it cannot reach LAN servers, "
            "so llama-swap work will fail over to WAN models. Use --attach-runner "
            "(and keep the session open), or let the app own the runner.")


def _queue_output_cap(job):
    """Output cap to use for the job's *current* model.

    An explicit job cap always wins. A mobile job applies the default terse
    cap only while it runs on a hosted provider; after an autoswitch or
    fallback to a local/LAN model it runs uncapped, matching the policy that
    own-hardware routes never get a default token cap.
    """
    if job.get("max_output_tokens") is not None:
        return job["max_output_tokens"]
    if not job.get("mobile"):
        return None
    provider = job.get("provider")
    model = job.get("model") or ""
    if is_local_or_lan_provider(provider) or \
            model.startswith(("local:", "llamaswap:")):
        return None
    return MOBILE_OUTPUT_TOKENS


def _queue_job_command(job):
    subcommand = "call" if job.get("provider", "gemini") == "gemini" else "openai-call"
    cmd = [sys.executable, "-B", os.path.abspath(__file__), subcommand,
           "--model", job["model"], "--json",
           "--workspace", job.get("workspace") or workspace_label()]
    if job.get("body_file"):
        cmd += ["--body-file", job["body_file"]]
    elif job.get("prompt_file"):
        cmd += ["--prompt-file", job["prompt_file"]]
    if job.get("mobile"):
        # The worker adds the terse instruction exactly once, for both
        # `interact` and direct `queue submit --mobile` jobs.
        cmd.append("--mobile")
    cap = _queue_output_cap(job)
    if cap is not None:
        cmd += ["--max-output-tokens", str(cap)]
    if job.get("thinking_budget") is not None:
        cmd += ["--thinking-budget", str(int(job["thinking_budget"]))]
    if job.get("timeout"):
        # Align the worker's own HTTP timeout with the job timeout: an explicit
        # --timeout above the environment default must not fail inside the
        # worker before the runner's deadline.
        cmd += ["--timeout", str(int(job["timeout"]))]
    if job.get("approval_topic"):
        cmd += ["--approval-topic", job["approval_topic"]]
    return cmd


# ---------- autoswitch ----------
#
# A retryable failure is usually about the model, not the payload: the server
# dropped the request, the model is overloaded, or it cannot answer at this
# length. Instead of waiting out a backoff and re-running the model that just
# failed, the queue re-dispatches the SAME payload to the next most suitable
# model. The chain ranked at submission is consulted first, then a fresh
# dispatch with the job's recorded context, excluding every model already
# tried. The job's max_attempts bounds the whole sequence.

_AUTOSWITCH_OFF = ("0", "false", "off", "no")


def autoswitch_enabled(job=None, environment=None):
    """Autoswitch is on by default; a job or the environment can turn it off."""
    if isinstance(job, dict) and job.get("autoswitch") is False:
        return False
    env = os.environ if environment is None else environment
    value = env.get("COWCAT_AI_AUTOSWITCH")
    if value is None:
        return True
    return value.strip().lower() not in _AUTOSWITCH_OFF


def _autoswitch_privacy(job):
    if job.get("sensitive"):
        return "this-device"
    domain = job.get("privacy")
    return domain if domain in _PRIVACY_DOMAINS else "wan-allowed"


def _autoswitch_eligible(job, model, provider, entry):
    if not provider or not isinstance(entry, dict):
        return False
    if circuit_open(model) or blacklist_refusal(model):
        return False
    # Never autoswitch a worker onto the primary's llama-swap server: the
    # swap would evict the conversation model it is sharing the box with.
    if _is_primary_llamaswap_server(provider, entry,
                                    job.get("primary_model") or None):
        return False
    return _privacy_allows(provider, _autoswitch_privacy(job), entry)


def _autoswitch_choose(job, tried):
    """Next most suitable model for this payload, or None.

    `tried` holds every model already attempted for the job."""
    tried_ids = [m for m in tried if m]
    tried_c = {canonical_model(m) for m in tried_ids}
    reg = load_registry_strict()
    for model in job.get("model_chain") or []:
        if not model or canonical_model(model) in tried_c:
            continue
        provider, entry = _registry_model(reg, model)
        if _autoswitch_eligible(job, model, provider, entry):
            return model, provider, entry
    task = (job.get("dispatch_task") or job.get("dispatch_why") or "").strip()
    if not task:
        return None
    cmd = [sys.executable, "-B", os.path.abspath(__file__), "dispatch",
           "--task", task[:400], "--json",
           "--privacy", _autoswitch_privacy(job)]
    if job.get("mobile"):
        cmd.append("--mobile")
    if tried_ids:
        cmd += ["--exclude", ",".join(sorted(tried_ids))]
    for key, flag in (("complexity", "--complexity"), ("policy", "--policy"),
                      ("needs", "--needs"), ("risk", "--risk")):
        value = job.get(key)
        if value:
            cmd += [flag, str(value)]
    env = worker_env(workspace=job.get("workspace") or workspace_label(),
                     sensitive=bool(job.get("sensitive")))
    # The re-rank must judge exclusion with the primary model the job was
    # submitted under, not whatever the long-lived runner inherited.
    if job.get("primary_model"):
        env["MODEL_ROUTER_PRIMARY_MODEL"] = job["primary_model"]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True,
                              timeout=90, env=env)
    except Exception:  # noqa: BLE001 - a failed re-rank keeps the old retry path
        return None
    if proc.returncode != 0:
        return None
    try:
        payload = json.loads(proc.stdout)
    except ValueError:
        return None
    for cand in [payload.get("primary")] + (payload.get("fallbacks") or []):
        if not isinstance(cand, dict):
            continue
        model = cand.get("model")
        if not model or canonical_model(model) in tried_c:
            continue
        provider, entry = _registry_model(reg, model)
        if _autoswitch_eligible(job, model, provider, entry):
            return model, provider, entry
    return None


# Queue workers get only what the router itself needs. Everything else in the
# parent environment (unrelated tokens, proxy overrides, DYLD_* tricks) stays out.
_WORKER_ENV_KEYS = (
    # PYTHONPATH/PYTHONHOME are deliberately absent: the worker runs the same
    # interpreter and script by absolute path, and an inherited module path lets
    # the caller shadow stdlib modules inside the node's worker process.
    "PATH", "HOME", "TMPDIR", "TZ", "LANG", "LC_ALL", "LC_CTYPE",
    "PYTHONDONTWRITEBYTECODE", "PYTHONIOENCODING", "SSL_CERT_FILE", "SSL_CERT_DIR",
    "GEMINI_API_KEY", "GH_TOKEN", "GITHUB_TOKEN",
    "MODEL_ROUTER_HOME", "MODEL_ROUTER_SCRIPT",
    "MODEL_ROUTER_PYTHON", "MODEL_ROUTER_WORKSPACE",
    "MODEL_ROUTER_KEYCHAIN", "MODEL_ROUTER_PRIMARY_MODEL",
    "LMSTUDIO_BASE_URL", "LMSTUDIO_API_KEY",
    "BIONIC_PROJECTS_DIR", "BIONICMETAL_DEVICE_POLICY",
    "COWCAT_AI_DEVICE_POLICY", "COWCAT_AI_WORKSPACE",
    "COWCAT_AI_ENABLE_OPEN_NET", "COWCAT_AI_LAN_TIMEOUT",
)


def worker_env(environment=None, workspace=None, sensitive=False):
    env = os.environ if environment is None else environment
    out = {k: env[k] for k in _WORKER_ENV_KEYS if k in env}
    # Every provider authenticates the same way: its key_env var must reach
    # queue workers that run openai-call (llama-swap servers and open-network
    # endpoints alike — Gemini's GEMINI_API_KEY is in the fixed list above).
    try:
        for name in _llamaswap_env_names() | _open_net_env_names():
            if name in env:
                out[name] = env[name]
    except Exception:  # noqa: BLE001 - never break the worker env
        pass
    out["MODEL_ROUTER_WORKSPACE"] = workspace or workspace_label()
    # Sensitive is a per-job property so a runner started earlier cannot
    # widen a job submitted while Sensitive mode was on.
    if sensitive:
        out["COWCAT_AI_SENSITIVE"] = "1"
    return out


def _llamaswap_env_names():
    return {s.get("key_env") for s in _llamaswap_servers()
            if isinstance(s, dict) and s.get("key_env")}


def _open_net_env_names():
    reg = load_json(REGISTRY_PATH, {})
    return {e.get("key_env") for e in open_net_endpoints(reg)
            if e.get("key_env")}


# Active workers of THIS runner process, for teardown on SIGTERM/SIGINT.
_ACTIVE_WORKERS = {}
_ACTIVE_WORKERS_LOCK = threading.Lock()
_STOP_REQUESTED = threading.Event()


def _register_worker(proc):
    with _ACTIVE_WORKERS_LOCK:
        _ACTIVE_WORKERS[proc.pid] = proc


def _prune_workers():
    with _ACTIVE_WORKERS_LOCK:
        for pid in [p for p, proc in _ACTIVE_WORKERS.items()
                    if proc.poll() is not None]:
            _ACTIVE_WORKERS.pop(pid, None)


def _terminate_active_workers(grace=5.0):
    with _ACTIVE_WORKERS_LOCK:
        procs = [p for p in _ACTIVE_WORKERS.values() if p.poll() is None]
    for proc in procs:
        try:
            proc.terminate()
        except OSError:
            pass
    deadline = time.time() + grace
    for proc in procs:
        try:
            proc.wait(timeout=max(0.1, deadline - time.time()))
        except subprocess.TimeoutExpired:
            try:
                proc.kill()
            except OSError:
                pass


def _process_is_router_worker(pid):
    try:
        result = subprocess.run(["ps", "-o", "command=", "-p", str(int(pid))],
                                capture_output=True, text=True, timeout=5)
    except Exception:  # noqa: BLE001 - best-effort check
        return False
    return result.returncode == 0 and "router.py" in (result.stdout or "")


def _terminate_worker(pid, grace=10.0):
    """Stop an orphaned worker left by a crashed runner. Only processes whose
    command line is a router worker are touched."""
    try:
        pid = int(pid or 0)
    except (TypeError, ValueError):
        return False
    if pid <= 1 or not _process_is_router_worker(pid):
        return False
    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return False
    deadline = time.time() + grace
    while time.time() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            return True
        time.sleep(0.1)
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    return True


class QueueWatcher:
    """Wait for queue directory changes without a polling loop.

    macOS kqueue reports entry changes in the jobs directory, so a submit wakes
    the runner immediately. Anywhere kqueue is unavailable (or the directory
    cannot be watched) this falls back to a bounded sleep."""

    def __init__(self, path, poll_s=0.5):
        self.poll_s = poll_s
        self._kq = None
        self._fd = None
        fd = None
        kq = None
        try:
            import select
            if hasattr(select, "kqueue"):
                fd = os.open(path, os.O_RDONLY)
                kq = select.kqueue()
                event = select.kevent(
                    fd, filter=select.KQ_FILTER_VNODE,
                    flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                    fflags=select.KQ_NOTE_WRITE | select.KQ_NOTE_RENAME
                    | select.KQ_NOTE_DELETE)
                kq.control([event], 0)
                self._kq, self._fd = kq, fd
                kq = fd = None  # ownership transferred to the watcher
        except Exception:  # noqa: BLE001 - fall back to polling
            pass
        finally:
            # A failure before ownership was assigned must not leak the fd/kq.
            if kq is not None:
                try:
                    kq.close()
                except Exception:  # noqa: BLE001
                    pass
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass

    def wait(self, timeout):
        if self._kq is None:
            time.sleep(min(timeout, self.poll_s))
            return
        try:
            self._kq.control(None, 1, timeout)
        except Exception:  # noqa: BLE001 - never let the watcher kill the runner
            time.sleep(min(timeout, self.poll_s))

    def close(self):
        if self._kq is not None:
            try:
                self._kq.close()
            except Exception:  # noqa: BLE001
                pass
            self._kq = None
        if self._fd is not None:
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = None


_CAPACITY_MARKERS = ("no slot", "busy", "at capacity",
                     "queue full", "loading model", "model is loading",
                     "temporarily unavailable", "http_503")

# An offline box is not a busy box. Treating ENETUNREACH as capacity meant 60
# backoffs (~20 minutes) of silent waiting before the job was allowed to rotate
# models. Two short retries ride out a blip; then the job fails its attempt and
# autoswitch moves it to something that answers.
_UNREACHABLE_MARKERS = ("unreachable", "no route to host", "connection refused",
                        "errno 61", "errno 64", "errno 65", "enetunreach",
                        "ehostunreach", "network is unreachable",
                        "nodename nor servname")
_UNREACHABLE_WAITS = 2


def _is_capacity_error(detail):
    """True when a failure means 'the server cannot take this now' rather than
    'this request is wrong'. Those retry without consuming an attempt."""
    low = (detail or "").lower()
    return any(marker in low for marker in _CAPACITY_MARKERS)


def _is_unreachable_error(detail):
    """True when the host itself did not answer; those fail fast and rotate."""
    low = (detail or "").lower()
    return any(marker in low for marker in _UNREACHABLE_MARKERS)


QUEUE_HEARTBEAT_SECONDS = 10
# Characters retained per child stream. Excess output is drained and discarded.
QUEUE_OUTPUT_CAP = 16 * 1024 * 1024


def _drain_capped(stream, limit):
    """Drain a child stream to EOF, keeping at most `limit` characters.

    Always reads to EOF so the child never blocks on a full pipe; output past
    the cap is discarded rather than spooled without bound."""
    chunks = []
    size = 0
    truncated = False
    while True:
        try:
            chunk = stream.read(65536)
        except Exception:  # noqa: BLE001
            break
        if not chunk:
            break
        if size < limit:
            keep = chunk[:limit - size]
            chunks.append(keep)
            size += len(keep)
            if len(keep) < len(chunk):
                truncated = True
        else:
            truncated = True
    try:
        stream.close()
    except Exception:  # noqa: BLE001
        pass
    return "".join(chunks), truncated


def _queue_run_job(job):
    job_id = job["id"]
    # A job queued before its model was blacklisted must not run as delegated
    # work either: the user picks blacklisted models manually, never the queue.
    refusal = blacklist_refusal(job.get("model"))
    if refusal:
        _queue_update(job_id, status="failed", error=refusal,
                      finished=now_iso(), pid=None, heartbeat=None)
        return
    job_env = worker_env(workspace=job.get("workspace") or workspace_label(),
                         sensitive=bool(job.get("sensitive")))
    # Drain child stdout/stderr concurrently on reader threads with a bounded
    # buffer. Reading only after exit deadlocked on a full pipe; spooling to
    # temporary files fixed the deadlock but let runaway output fill the disk.
    try:
        proc = subprocess.Popen(
            _queue_job_command(job), stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, env=job_env)
    except Exception as e:  # noqa: BLE001
        _queue_update(job_id, status="failed", error=str(e), finished=now_iso())
        return
    captured = {"out": ("", False), "err": ("", False)}

    def _collect(key, stream):
        try:
            captured[key] = _drain_capped(stream, QUEUE_OUTPUT_CAP)
        except Exception:  # noqa: BLE001
            captured[key] = ("", False)

    readers = [
        threading.Thread(target=_collect, args=("out", proc.stdout), daemon=True),
        threading.Thread(target=_collect, args=("err", proc.stderr), daemon=True),
    ]
    for reader in readers:
        reader.start()

    def _collect_output():
        for reader in readers:
            reader.join(timeout=10)
        out, out_cut = captured["out"]
        err, err_cut = captured["err"]
        if out_cut:
            out += "\n[...output truncated at %d chars]" % QUEUE_OUTPUT_CAP
        if err_cut:
            err += "\n[...stderr truncated at %d chars]" % QUEUE_OUTPUT_CAP
        return out, err

    _register_worker(proc)
    _queue_update(job_id, pid=proc.pid, heartbeat=now_iso())
    started = time.time()
    last_heartbeat = started
    timeout = max(10, int(job.get("timeout")
                          or default_model_timeout(job.get("model"),
                                                   job.get("provider"),
                                                   job.get("family"))))
    timed_out = False
    while proc.poll() is None:
        time.sleep(1.0)
        current = queue_load(job_id) or {}
        if current.get("cancel_requested"):
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
            _collect_output()
            _queue_update(job_id, status="cancelled", finished=now_iso(),
                          pid=None, expected_pid=proc.pid)
            return
        if time.time() - started > timeout:
            timed_out = True
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
            break
        if time.time() - last_heartbeat >= QUEUE_HEARTBEAT_SECONDS:
            last_heartbeat = time.time()
            _queue_update(job_id, heartbeat=now_iso(), expected_pid=proc.pid)
    proc.wait()
    out, err = _collect_output()
    current = queue_load(job_id) or {}
    if current.get("cancel_requested"):
        _queue_update(job_id, status="cancelled", finished=now_iso(),
                      pid=None, expected_pid=proc.pid)
        return
    max_attempts = max(1, int(job.get("max_attempts", 3)))
    attempts = int(job.get("attempts", 1))
    detail = (err or out or "job failed").strip()[:2000]
    if timed_out:
        rc = -1
        # Same envelope as a provider failure so callers can classify it; the
        # text alone left tooling with an untyped error.
        detail = json.dumps({"error": "worker_timeout", "code": 1,
                             "detail": "queue worker stopped the attempt after %ss"
                                       % timeout})
    else:
        rc = proc.returncode
    if rc == 0:
        try:
            result = json.loads(out)
        except ValueError:
            result = {"reply": out}
        payload = result if isinstance(result, dict) else {}
        _queue_update(job_id, status="succeeded", result=result,
                      error=None, finished=now_iso(), pid=None,
                      heartbeat=None, expected_pid=proc.pid,
                      truncated=bool(payload.get("truncated")))
        try:
            reply = payload.get("reply")
            fitness_record(job.get("model"), job_task_class(job), True,
                           latency_s=payload.get("duration_s"),
                           empty=isinstance(reply, str) and not reply.strip(),
                           truncated=payload.get("finish_reason") == "length",
                           retries=max(0, attempts - 1),
                           cost_usd=payload.get("cost_usd"))
        except Exception:  # noqa: BLE001 - telemetry must never break a job
            pass
        # Optional silent review: grade the finished answer in a detached
        # process unless this job was submitted with the setting off. Never
        # touches the queue, the inbox or this job record.
        if job.get("auto_review", True) is not False:
            _auto_review_launch(job_id, env=job_env)
        return
    terminal = rc in (4, 5, 6)
    # A negative rc is a signal death (runner restart, supervisor kill): the
    # work never had a fair chance, so it retries like any transport failure.
    retryable = rc in (1, 2, 7, -1) or rc >= 500 or rc < 0
    # A server that is busy or still loading is not a failed attempt: queue the
    # job again shortly and do not spend one of its attempts on the wait.
    capacity_waits = int(job.get("capacity_retries", 0))
    if retryable and not terminal:
        unreachable = _is_unreachable_error(detail)
        waits_allowed = _UNREACHABLE_WAITS if unreachable else 60
        if (_is_capacity_error(detail) or unreachable) \
                and capacity_waits < waits_allowed:
            capacity_waits += 1
            delay = (3 + secrets.randbelow(3) if unreachable
                     else 5 + min(30, capacity_waits * 2) + secrets.randbelow(5))
            _queue_update(
                job_id, expected_pid=proc.pid, status="queued", error=detail,
                attempts=max(0, attempts - 1), capacity_retries=capacity_waits,
                run_after=(datetime.now(PACIFIC)
                           + timedelta(seconds=delay)).isoformat(),
                pid=None, heartbeat=None,
                event=("%s %d: %s; retrying in %ds"
                       % ("reachability retry" if unreachable else "capacity wait",
                          capacity_waits, (detail or "")[:100], delay)))
            return
    if retryable and not terminal and attempts < max_attempts:
        base = max(0.1, float(job.get("retry_backoff", 10)))
        delay = 60 if rc == 2 else (base / 2 if rc == 7 else min(120, base * attempts))
        tried = list(dict.fromkeys([*(job.get("tried_models") or []),
                                    job.get("model")]))
        # Autoswitch: same payload, next most suitable model, right away. A
        # model-level failure is not an invitation to wait out a backoff on
        # the model that just failed.
        choice = _autoswitch_choose(job, tried) if autoswitch_enabled(job) else None
        if choice:
            next_model, next_provider, next_entry = choice
            switches = int(job.get("autoswitches", 0)) + 1
            chain = list(job.get("model_chain") or [job.get("model")])
            if next_model not in chain:
                chain.append(next_model)
            next_family = next_entry.get("family") or next_provider
            fields = dict(
                status="queued", error=detail,
                model=next_model, provider=next_provider, family=next_family,
                model_chain=chain, model_index=chain.index(next_model),
                tried_models=tried, autoswitches=switches,
                run_after=now_iso(), pid=None, heartbeat=None)
            if not job.get("timeout_explicit"):
                # Moving to a model in another location class gets that
                # class's default: a job that started on a hosted model must
                # not stay capped at 600 s once it lands on a LAN server.
                fields["timeout"] = default_model_timeout(
                    next_model, next_provider, next_family)
            _queue_update(
                job_id, expected_pid=proc.pid, **fields,
                event=("autoswitch %d: %s failed (%s); redispatching to %s"
                       % (switches, job.get("model"), (detail or "")[:120],
                          next_model)))
            return
        blacklisted = blacklist_models()
        chain = job.get("model_chain") or [job.get("model")]
        start = int(job.get("model_index", 0)) + 1
        # Skip blacklisted (manual-only) fallbacks; they are never delegated.
        next_model = next((m for m in chain[start:]
                           if m and canonical_model(m) not in blacklisted), None)
        if next_model:
            index = chain.index(next_model)
            reg = load_registry_strict()
            next_provider, next_entry = _registry_model(reg, next_model)
            fields = {"status": "queued", "error": detail,
                      "model": next_model, "model_index": index,
                      "tried_models": tried,
                      "run_after": (datetime.now(PACIFIC)
                                    + timedelta(seconds=delay)).isoformat(),
                      "pid": None, "heartbeat": None}
            if next_entry:
                fields["provider"] = next_provider
                fields["family"] = next_entry.get("family") or next_provider
            if not job.get("timeout_explicit"):
                fields["timeout"] = default_model_timeout(
                    next_model, next_provider,
                    (next_entry or {}).get("family") or next_provider)
            _queue_update(job_id, expected_pid=proc.pid, **fields)
            return
    _queue_update(job_id, status="failed", error=detail,
                  finished=now_iso(), pid=None, heartbeat=None,
                  expected_pid=proc.pid)
    try:
        fitness_record(job.get("model"), job_task_class(job), False,
                       latency_s=time.time() - started,
                       retries=max(0, attempts - 1))
    except Exception:  # noqa: BLE001 - telemetry must never break a job
        pass


def queue_summary(jobs=None):
    """Status counts. Pass `jobs` to count a visible (workspace-scoped) view
    so header totals always agree with the rows the caller can see; without
    it the counts cover the whole queue."""
    if jobs is None:
        jobs = queue_all()
    counts = {"queued": 0, "running": 0, "succeeded": 0,
              "failed": 0, "cancelled": 0}
    for job in jobs:
        status = job.get("status", "unknown")
        counts[status] = counts.get(status, 0) + 1
    counts["total"] = len(jobs)
    counts["runner_alive"] = _queue_runner_alive()
    return counts


def _queue_readable(job, args=None):
    """Whether the caller may read this job's payload and result."""
    owner = (job.get("workspace") or "").strip()
    caller = (workspace_label() or "").strip()
    # Legacy records with no owner remain readable for compatibility.
    return not owner or owner == caller or _queue_operator(args)


def _queue_assert_readable(job, action, args=None):
    if _queue_readable(job, args):
        return
    fail(EXIT_TASK, "queue_not_owner",
         "job %s belongs to workspace %r; %r may not %s it "
         "(operator override: --force or COWCAT_AI_OPERATOR=1)"
         % (job.get("id"), job.get("workspace", ""), workspace_label(), action),
         owner=job.get("workspace", ""), caller=workspace_label())


def _queue_summary_row(job):
    """Metadata-only row for status/activity: never includes prompts or results."""
    keys = ("id", "status", "created", "updated", "started", "finished",
            "model", "provider", "workspace", "attempts", "timeout",
            "priority", "error")
    row = {key: job.get(key) for key in keys}
    handoff = job.get("handoff")
    if isinstance(handoff, dict):
        row["delivery_state"] = handoff.get("delivery_state")
    return row


def cmd_queue_updates(args):
    job = queue_load(args.id)
    if not job:
        fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
    _queue_assert_readable(job, "read updates for", args)
    deadline = time.time() + max(0, args.wait)
    while True:
        events = job.get("events") or []
        chunk = events[args.since:]
        if chunk:
            print(json.dumps({"schema": 1, "job_id": args.id,
                              "status": job.get("status"),
                              "events": chunk,
                              "next": args.since + len(chunk)}, indent=2))
            return 0
        if job.get("status") in ("succeeded", "failed", "cancelled") \
                or time.time() >= deadline:
            print(json.dumps({"schema": 1, "job_id": args.id,
                              "status": job.get("status"), "events": [],
                              "next": args.since}, indent=2))
            return 0
        time.sleep(0.5)
        job = queue_load(args.id) or job


def cmd_queue_watch(args):
    job = queue_load(args.id)
    if not job:
        fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
    _queue_assert_readable(job, "watch", args)
    seen = int(args.since)
    while True:
        events = job.get("events") or []
        for event in events[seen:]:
            print(json.dumps({"job_id": args.id, **event}), flush=True)
            seen += 1
        if job.get("status") in ("succeeded", "failed", "cancelled"):
            return 0
        time.sleep(0.5)
        job = queue_load(args.id) or job


def _queue_delivery_recovery():
    """Rebuild derived inbox hints from canonical terminal handoff jobs.

    The job file is the durable floor (delivery_state=ready travels with the
    terminal status in one save); inbox entries are convenience hints that a
    crash between saves can lose. This scan restores missing hints so no ready
    handoff goes unannounced, and it runs at runner startup and on every inbox
    read — kqueue wakeups are an optimization, never the event log.

    Fail-closed: an unreadable/corrupt job file is warned about and skipped,
    never quarantined or treated as undelivered. An expired claim counts as
    ready-equivalent (the claiming consumer crashed before acking) — but only
    for terminal jobs; a stale claim on requeued work is not a completion.

    The read-modify-write of the shared inbox runs under state_lock so two
    concurrent pollers cannot overwrite each other's hints. Callers must NOT
    hold that lock (flock does not nest across file descriptors).
    """
    with state_lock():
        return _queue_delivery_recovery_locked()


def _queue_delivery_recovery_locked():
    _queue_dirs()
    repaired = 0
    inbox = load_json(QUEUE_INBOX_PATH, [])
    if not isinstance(inbox, list):
        inbox = []
    known = {e.get("job_id") for e in inbox if isinstance(e, dict)}
    now = datetime.now(PACIFIC)
    for name in sorted(os.listdir(QUEUE_JOBS_DIR)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(QUEUE_JOBS_DIR, name)
        try:
            with open(path, "r", encoding="utf-8") as f:
                job = json.load(f)
        except (OSError, ValueError):
            WARNINGS.append(
                "WARNING: queue job %s unreadable; delivery recovery skipped"
                % path)
            continue
        if not isinstance(job, dict) or not job.get("id"):
            continue
        handoff = job.get("handoff")
        if not isinstance(handoff, dict):
            continue
        state = handoff.get("delivery_state")
        recoverable = False
        if state == "ready" and _queue_terminal(job):
            recoverable = True
        elif state == "claimed" and _queue_terminal(job):
            expires = _parse_aware(handoff.get("claim_expires"))
            if expires and expires <= now:
                recoverable = True
        if not recoverable or job["id"] in known:
            continue
        inbox.append({"ts": now.isoformat(), "job_id": job["id"],
                      "workspace": job.get("workspace", ""),
                      "state": job.get("status", ""),
                      "model": job.get("model", ""),
                      "error": job.get("error"), "read": False})
        known.add(job["id"])
        repaired += 1
    trimmed = _queue_inbox_trim(inbox, now)
    if repaired or trimmed != inbox:
        save_json(QUEUE_INBOX_PATH, trimmed)
    return repaired


def _queue_inbox_controller_rows(rows, controller):
    """Controller-scoped view of inbox rows for the claim-based consumer.

    Rows whose job carries a handoff envelope owned by another controller can
    never be claimed here. Returning them made every poll spawn a doomed
    `queue claim` per foreign row, and a backlog of foreign/legacy rows could
    push a fresh completion past the consumer's scan window. Each returned row
    is annotated with `_handoff` (true when the job carries an envelope) so
    the consumer can resolve legacy rows without a subprocess round-trip."""
    out = []
    for row in rows:
        if not isinstance(row, dict):
            continue
        job = queue_load(row.get("job_id") or "")
        handoff = job.get("handoff") if isinstance(job, dict) else None
        annotated = dict(row)
        if isinstance(handoff, dict):
            if handoff.get("controller") != controller:
                continue
            annotated["_handoff"] = True
            annotated["_delivery_state"] = handoff.get("delivery_state")
        else:
            annotated["_handoff"] = False
        out.append(annotated)
    return out


def cmd_queue_inbox(args):
    _queue_delivery_recovery()
    controller = getattr(args, "controller", None)
    with state_lock():
        inbox = load_json(QUEUE_INBOX_PATH, [])
        if args.workspace:
            scoped = [e for e in inbox if e.get("workspace") == args.workspace]
        else:
            scoped = list(inbox)
        rows = (_queue_inbox_controller_rows(scoped, controller)
                if controller else list(scoped))
        if args.mark_read:
            shown_ids = {row.get("job_id") for row in rows}
            for e in inbox:
                if args.workspace and e.get("workspace") != args.workspace:
                    continue
                # With a controller filter, clear only the rows this consumer
                # was shown (its own handoffs and legacy rows); another
                # conversation's handoff hint must survive until it reads it.
                if controller and e.get("job_id") not in shown_ids:
                    continue
                e["read"] = True
            save_json(QUEUE_INBOX_PATH, inbox)
    if args.json:
        print(json.dumps({"schema": 1, "notifications": rows}, indent=2))
    else:
        if not rows:
            print("inbox empty")
        for e in rows:
            print("%s %-9s %-14s %s" % (e.get("ts", "")[:19], e.get("state"),
                                        e.get("job_id"), e.get("error") or ""))
    return 0


def cmd_queue_ensure_runner(args):
    """Start a queue runner unless one already holds the lock.

    The app calls this when it re-adopts pending handoffs, so a queue that
    outlived a crashed/replaced runner resumes under the app's own Local
    Network permission and lifecycle. Prints whether a runner was started."""
    attach = bool(getattr(args, "attach_runner", False))
    started = _queue_ensure_runner(max(1, getattr(args, "workers", 4)),
                                   attach=attach)
    warning = (_queue_runner_lan_warning()
               if started and not _queue_runner_attached_requested(attach)
               else None)
    if args.json:
        payload = {"schema": 1, "runner_started": started,
                   "runner_alive": _queue_runner_alive()}
        if warning:
            payload["warnings"] = [warning]
        print(json.dumps(payload, indent=2))
    else:
        print("queue runner started" if started
              else "queue runner already active")
    return 0


def cmd_queue_handoffs(args):
    """Non-delivered handoffs owned by one controller (durable discovery).

    The app's idle watcher tracks job ids in memory only; after a restart or
    a session switch it asks the dispatcher which handoffs this conversation
    is still owed, so a completion that lands later still wakes the primary
    instead of sitting unclaimed in the inbox."""
    controller = args.controller
    rows = []
    for job in queue_all():
        handoff = job.get("handoff")
        if not isinstance(handoff, dict):
            continue
        if handoff.get("controller") != controller:
            continue
        if handoff.get("delivery_state") == "delivered":
            continue
        rows.append({"id": job.get("id"),
                     "status": job.get("status"),
                     "delivery_state": handoff.get("delivery_state"),
                     "requested_delivery": handoff.get("requested_delivery")})
    if args.json:
        print(json.dumps({"schema": 1, "handoffs": rows}, indent=2))
    else:
        for row in rows:
            print("%-14s %-9s %s" % (row["id"], row["status"],
                                     row["delivery_state"]))
        if not rows:
            print("no pending handoffs")
    return 0


def _resolve_run_after(schedule=None, run_after=None):
    """Resolve a queue job's run_after from --schedule / --run-after.

    run_now (default) and run_later queue immediately (run_after = now); a
    hold/schedule uses at:<ISO> or --run-after <ISO>, which must parse as ISO.
    Returns an ISO timestamp string, or fail()es with a structured error."""
    if run_after:
        parsed = _parse_aware(run_after)
        if parsed is None:
            fail(EXIT_TASK, "queue", "invalid --run-after ISO: %r" % run_after)
        return parsed.isoformat()
    sched = (schedule or "run_now").strip()
    if sched in ("run_now", "run_later"):
        return now_iso()
    if sched.startswith("at:"):
        iso = sched[3:].strip()
        parsed = _parse_aware(iso)
        if parsed is None:
            fail(EXIT_TASK, "queue", "invalid --schedule time: %r" % iso)
        return parsed.isoformat()
    fail(EXIT_TASK, "queue", "invalid --schedule: %r" % sched)


def cmd_queue_submit(args):
    _queue_dirs()
    if not args.model:
        fail(EXIT_FAIL, "queue", "--model is required")
    if not (args.prompt or args.prompt_file or args.body_file):
        fail(EXIT_FAIL, "queue", "one of --prompt, --prompt-file, or --body-file is required")
    reg = load_registry_strict()
    provider, entry = _registry_model(reg, args.model)
    if not entry:
        fail(EXIT_POLICY, "unknown_model",
             "model '%s' is not in the registry" % args.model, model=args.model)
    refusal = _primary_server_refusal(reg, args.model)
    if refusal:
        fail(EXIT_POLICY, "model_reserved", refusal, model=args.model)
    refusal = blacklist_refusal(args.model)
    if refusal:
        fail(EXIT_POLICY, "model_blacklisted", refusal, model=args.model)
    fam = entry.get("family") or provider
    fallback_models = [x.strip() for x in
                       (getattr(args, "fallback_models", "") or "").split(",")
                       if x.strip()]
    for fb in fallback_models:
        if not _registry_model(reg, fb)[1]:
            fail(EXIT_POLICY, "unknown_model",
                 "fallback model '%s' is not in the registry" % fb)
    # Fallbacks must not put a worker back on the primary's llama-swap server
    # or on a blacklisted (manual-only) model; the chain is advisory, so those
    # candidates are dropped.
    fallback_models = [fb for fb in fallback_models
                       if not _primary_server_refusal(reg, fb)
                       and not blacklist_refusal(fb)]
    sensitive = sensitive_mode()
    if sensitive:
        for candidate in [args.model] + fallback_models:
            cprov, centry = _registry_model(reg, candidate)
            detail = sensitive_refusal(cprov, centry, candidate)
            if detail:
                fail(EXIT_POLICY, "privacy_domain", detail, model=candidate)
    # The privacy domain is stamped on the job so a later autoswitch re-rank
    # cannot move private work to a WAN model.
    privacy_domain = getattr(args, "privacy", None) or "wan-allowed"
    if sensitive and privacy_domain != "this-device":
        privacy_domain = "trusted-LAN"
    if getattr(args, "policy", "") == "private" or \
            getattr(args, "private_only", False):
        privacy_domain = "this-device"
    if privacy_domain != "wan-allowed":
        for candidate in [args.model] + fallback_models:
            cprov, centry = _registry_model(reg, candidate)
            if cprov and not _privacy_allows(cprov, privacy_domain, centry):
                fail(EXIT_POLICY, "privacy_domain",
                     "model %s is %s; refused by privacy domain %s"
                     % (candidate, cprov, privacy_domain), model=candidate)
    dispatch_task = (getattr(args, "dispatch_task", None) or "").strip()
    if not dispatch_task and args.prompt:
        dispatch_task = args.prompt.strip()[:300]
    if not dispatch_task and args.prompt_file:
        # Keep a task descriptor for autoswitch re-ranking when the payload
        # arrived as a file and the caller supplied no --dispatch-task.
        dispatch_task = peek_text(args.prompt_file, 300).strip()
    # Master rule: code dispatches default to no thinking; an explicit
    # --thinking-budget/--no-thinking always wins. The payload head is read for
    # file-based jobs so a code review submitted as a file is still code.
    task_class = classify_task(classification_text(
        dispatch_task=dispatch_task, prompt=args.prompt or "",
        prompt_file=None if args.body_file else args.prompt_file))
    explicit_budget, _ = explicit_thinking_budget(args)
    thinking_budget, thinking_explicit = resolve_thinking_budget(
        explicit_budget, task_class)
    # The UI-selected primary conversation model never takes dispatch work —
    # a subtask would bounce back to the model already waiting on it.
    primary = _primary_model_ident()
    if primary:
        for candidate in [args.model] + fallback_models:
            if _is_primary(candidate, primary):
                fail(EXIT_FAIL, "primary_model",
                     "%s is the primary conversation model; the dispatcher never "
                     "gives it dispatch work" % candidate, model=candidate)
    # The idempotency scan and the insert share one lock scope so that, across
    # any interleaving of concurrent submitters, at most one durable job exists
    # per (controller, idempotency_key). A dedup hit returns before any file
    # write; a unique key can never be inserted twice.
    with state_lock():
        if getattr(args, "idempotency_key", None):
            # Idempotency is controller-scoped: the same key under a different
            # controller is a separate handoff and must not replay someone else's.
            new_controller = _submit_controller(args)
            for existing in queue_all():
                if existing.get("idempotency_key") != args.idempotency_key:
                    continue
                if existing.get("status") not in ("queued", "running",
                                                  "succeeded"):
                    continue
                existing_controller = \
                    (existing.get("handoff") or {}).get("controller") \
                    or existing.get("workspace") or ""
                if existing_controller != new_controller:
                    continue
                print(json.dumps({"id": existing["id"],
                                  "status": existing["status"],
                                  "deduplicated": True}, indent=2))
                return 0
        job_id = "q" + secrets.token_hex(6)
        # Resolve/validate the schedule before any payload write so an invalid
        # schedule can never leave an orphan body file behind.
        run_after = _resolve_run_after(getattr(args, "schedule", None),
                                       getattr(args, "run_after", None))
        prompt_path = body_path = None
        if args.body_file:
            body_path = os.path.join(QUEUE_BODIES_DIR, job_id + ".json")
            _write_private(body_path,
                           _read_text_file(args.body_file, "body_file"))
        else:
            prompt = args.prompt
            if args.prompt_file:
                prompt = _read_text_file(args.prompt_file, "queue")
            prompt_path = os.path.join(QUEUE_BODIES_DIR, job_id + ".prompt")
            _write_private(prompt_path, prompt or "")
        ts = now_iso()
        job = {"id": job_id, "status": "queued", "created": ts, "updated": ts,
               "started": None, "finished": None, "heartbeat": None,
               "workspace": args.workspace or workspace_label(),
               "provider": provider, "family": fam,
               "model": args.model,
               "primary_model": _primary_model_ident(),
               "sensitive": sensitive,
               "privacy": privacy_domain,
               "complexity": getattr(args, "complexity", "medium"),
               "policy": getattr(args, "policy", "balanced"),
               "needs": getattr(args, "needs", None),
               "risk": getattr(args, "risk", "normal"),
               "dispatch_task": dispatch_task,
               "task_class": task_class,
               "thinking_budget": thinking_budget,
               "thinking_explicit": thinking_explicit,
               # Snapshot the visible app setting at submission: a long-lived
               # runner's environment predates later Settings toggles.
               "auto_review": auto_review_enabled(),
               "autoswitch": not getattr(args, "no_autoswitch", False),
               "autoswitches": 0,
               "model_chain": [args.model] + fallback_models,
               "model_index": 0,
               "prompt_file": prompt_path,
               "body_file": body_path, "max_output_tokens": args.max_output_tokens,
               "mobile": mobile_mode(args),
               "approval_topic": args.approval_topic, "priority": args.priority,
               "attempts": 0, "max_attempts": max(1, getattr(args, "max_attempts", 3)),
               "timeout": resolve_model_timeout(getattr(args, "timeout", None),
                                                args.model, provider, fam),
               "timeout_explicit": getattr(args, "timeout", None) is not None,
               "retry_backoff": max(0.1, float(getattr(args, "retry_backoff", 10))),
               "idempotency_key": getattr(args, "idempotency_key", None),
               "run_after": run_after,
               "events": [{"ts": ts, "state": "queued", "message": "submitted", "error": None}],
               "pid": None, "result": None, "error": None}
        if getattr(args, "controller", None) is not None or \
                getattr(args, "delivery", None) is not None:
            job["handoff"] = handoff_envelope(
                _submit_controller(args), args.delivery or "notify")
        queue_save(job)
    started = False
    attach = _queue_runner_attached_requested(getattr(args, "attach_runner", False))
    if not args.no_start:
        started = _queue_ensure_runner(args.workers,
                                       attach=getattr(args, "attach_runner", False))
    warnings = []
    if started and not attach:
        _lan_warning = _queue_runner_lan_warning()
        if _lan_warning:
            warnings.append(_lan_warning)
    dispatch_note = {
        "model": args.model,
        "why": (getattr(args, "dispatch_why", None)
                or "explicit model chosen by the caller"),
        "fallbacks": fallback_models,
        "provider": provider,
        "thinking_budget": thinking_budget,
        "thinking_default": bool(thinking_budget is not None
                                 and not thinking_explicit),
    }
    if args.json:
        print(json.dumps({**job, "runner_started": started,
                          "runner_attached": attach,
                          "warnings": warnings,
                          "dispatch": dispatch_note}, indent=2))
    else:
        print("queued %s → %s (%s)\n  why: %s%s"
              % (job_id, job["model"], provider, dispatch_note["why"],
                 "\n  fallbacks: " + ", ".join(fallback_models) if fallback_models else ""))
        for warning in warnings:
            print("warning: " + warning, file=sys.stderr)
    return 0


def cmd_queue_batch(args):
    """Enqueue one job per payload file per model.

    The dispatcher owns the fan-out and the capacity: the runner claims a job
    only when that model (or LAN server) has a free slot, so a batch of large
    payloads no longer stampedes a single-slot server."""
    _queue_dirs()
    payload_dir = os.path.abspath(os.path.expanduser(args.payload_dir))
    pattern = args.pattern or "*"
    files = sorted(p for p in glob.glob(os.path.join(payload_dir, pattern))
                   if os.path.isfile(p))
    if not files:
        fail(EXIT_FAIL, "payload_dir",
             "no payload files matching %r in %s" % (pattern, payload_dir))
    models = [m.strip() for m in (args.model or []) if m.strip()]
    if not models:
        fail(EXIT_FAIL, "batch", "--model is required (repeat it for each model)")
    reg = load_registry_strict()
    for model in models:
        refusal = _primary_server_refusal(reg, model)
        if refusal:
            fail(EXIT_POLICY, "model_reserved", refusal, model=model)
        refusal = blacklist_refusal(model)
        if refusal:
            fail(EXIT_POLICY, "model_blacklisted", refusal, model=model)
    created = []
    first = True
    for model in models:
        for path in files:
            cmd = [sys.executable, "-B", os.path.abspath(__file__),
                   "queue", "submit", "--model", model,
                   "--prompt-file", path, "--json",
                   "--priority", args.priority,
                   "--max-attempts", str(args.max_attempts),
                   "--retry-backoff", str(args.retry_backoff)]
            if args.timeout is not None:
                cmd += ["--timeout", str(args.timeout)]
            if args.max_output_tokens is not None:
                cmd += ["--max-output-tokens", str(args.max_output_tokens)]
            if getattr(args, "thinking_budget", None) is not None:
                cmd += ["--thinking-budget", str(args.thinking_budget)]
            if getattr(args, "no_thinking", False):
                cmd.append("--no-thinking")
            if getattr(args, "privacy", None):
                cmd += ["--privacy", args.privacy]
            if getattr(args, "private_only", False):
                cmd.append("--private-only")
            if getattr(args, "no_autoswitch", False):
                cmd.append("--no-autoswitch")
            if getattr(args, "approval_topic", None):
                cmd += ["--approval-topic", args.approval_topic]
            cmd += ["--workspace", args.workspace or workspace_label()]
            task = ((args.dispatch_task_prefix or "") + os.path.basename(path))[:300]
            cmd += ["--dispatch-task", task]
            if first:
                cmd += ["--workers", str(args.workers)]
                first = False
            if args.no_start:
                cmd.append("--no-start")
            proc = subprocess.run(cmd, capture_output=True, text=True)
            if proc.returncode != 0:
                fail(EXIT_FAIL, "batch_submit",
                     "%s: %s" % (os.path.basename(path),
                                 (proc.stderr or proc.stdout).strip()[:300]))
            out = json.loads(proc.stdout)
            created.append({"model": model,
                            "payload": os.path.basename(path),
                            "id": out["id"],
                            "thinking_budget": out.get("thinking_budget"),
                            "thinking_default": bool(
                                out.get("thinking_budget") is not None
                                and not out.get("thinking_explicit"))})
    print(json.dumps({"schema": 1, "count": len(created),
                      "payloads": len(files), "models": models,
                      "jobs": created}, indent=2))
    return 0


def cmd_queue_list(args):
    jobs = [job for job in queue_all() if _queue_readable(job, args)]
    counts = queue_summary(jobs)
    # Active work first (so a burst of newer terminal jobs cannot push it out
    # of the activity/tool window), then newest terminal records.
    active = [j for j in jobs if j.get("status") in ("running", "queued")]
    active.sort(key=lambda j: (0 if j.get("status") == "running" else 1,
                               j.get("created") or ""))
    terminal = [j for j in jobs if j.get("status") not in ("running", "queued")]
    terminal.sort(key=lambda j: j.get("updated") or j.get("created") or "",
                  reverse=True)
    shown = (active + terminal)[:max(0, args.limit)]
    if args.json:
        print(json.dumps({"schema": 1, "counts": counts,
                          "jobs": shown}, indent=2))
        return 0
    print("Queue: %(queued)d queued · %(running)d running · "
          "%(succeeded)d succeeded · %(failed)d failed · %(cancelled)d cancelled"
          % counts)
    for job in shown:
        print("  %-14s %-9s %-38s ws=%s" %
              (job["id"], job.get("status", "?"), job.get("model", "?"),
               job.get("workspace", "?")))
    return 0


def cmd_queue_get(args):
    job = queue_load(args.id)
    if not job:
        fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
    _queue_assert_readable(job, "read", args)
    if args.json:
        print(json.dumps(job, indent=2))
    else:
        print("%s %s %s" % (job["id"], job.get("status"),
                            job.get("model")))
        if job.get("result"):
            print(json.dumps(job["result"], indent=2)[:8000])
        if job.get("error") and job.get("status") in ("failed", "cancelled"):
            print(job["error"])
    return 0


def _queue_operator(args=None, env=None):
    """True when the caller may act across workspaces (the node's operator).

    The dispatcher is shared by every agent in the mesh, so a job belongs to the
    workspace that submitted it. Only that workspace, or an explicit operator
    override, may cancel, retry or purge it."""
    env = os.environ if env is None else env
    return bool(getattr(args, "force", False)) or env.get("COWCAT_AI_OPERATOR") == "1"


def _queue_assert_owner(job, action, args=None):
    """Refuse cross-workspace queue mutation, and leave an audit event."""
    owner = (job.get("workspace") or "").strip()
    caller = (workspace_label() or "").strip()
    if not owner or owner == caller or _queue_operator(args):
        return
    detail = ("job %s belongs to workspace %r; %r may not %s it "
              "(operator override: --force or COWCAT_AI_OPERATOR=1)"
              % (job.get("id"), owner, caller, action))
    try:
        job.setdefault("events", []).append({
            "ts": now_iso(), "state": job.get("status", "?"),
            "message": "refused %s by workspace %r" % (action, caller),
            "error": {"error": "queue_not_owner", "detail": detail}})
        queue_save(job)
    except Exception:  # noqa: BLE001 - the refusal itself must not crash
        pass
    fail(EXIT_TASK, "queue_not_owner", detail, owner=owner, caller=caller)


def cmd_queue_cancel(args):
    with state_lock():
        job = queue_load(args.id)
        if not job:
            fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
        _queue_assert_owner(job, "cancel", args)
        if _queue_terminal(job):
            print("job %s is already %s" % (args.id, job["status"]))
            return 0
        job["cancel_requested"] = True
        job["cancel_requested_by"] = workspace_label()
        job["updated"] = now_iso()
        job["events"] = list(job.get("events") or []) + [{
            "ts": job["updated"], "state": job.get("status", "queued"),
            "message": "cancel requested by workspace %r%s"
                       % (workspace_label(),
                          " (operator)" if _queue_operator(args) else ""),
            "error": None}]
        queue_save(job)
        pid = job.get("pid")
    if job.get("status") == "queued":
        _queue_update(args.id, status="cancelled", finished=now_iso())
    elif pid:
        try:
            os.kill(int(pid), signal.SIGTERM)
        except OSError:
            pass
    print("cancellation requested for %s" % args.id)
    return 0


def _parse_aware(iso_text):
    """Parse an ISO timestamp this module produced; None when unusable."""
    if not isinstance(iso_text, str):
        return None
    iso_text = iso_text.strip()
    # Python 3.9 (still supported for checkout runs) predates fromisoformat's
    # support for the RFC 3339 `Z` suffix.
    if iso_text.endswith(("Z", "z")):
        iso_text = iso_text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(iso_text)
    except (TypeError, ValueError):
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=PACIFIC)
    return dt


def cmd_queue_claim(args):
    """Atomically claim a ready handoff for delivery (claim/ack protocol).

    The claim token + lease make double-delivery impossible across consumers:
    only one live claim exists at a time, and an expired claim returns the
    handoff to its owner's next attempt. All state changes go through here —
    consumers never write core JSON directly.
    """
    lease_s = max(1, int(getattr(args, "lease", 120)))
    controller = args.controller or workspace_label()
    with state_lock():
        job = queue_load(args.id)
        if not job:
            fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
        handoff = job.get("handoff")
        if not isinstance(handoff, dict):
            fail(EXIT_TASK, "not_claimable",
                 "job '%s' carries no handoff envelope" % args.id)
        # Scope is checked before any state-specific result: another
        # conversation never even learns the delivery state of this handoff.
        if handoff.get("controller") != controller:
            fail(EXIT_TASK, "controller_mismatch",
                 "handoff belongs to controller '%s'"
                 % handoff.get("controller"), requested=controller)
        state = handoff.get("delivery_state")
        now = datetime.now(PACIFIC)
        if state == "delivered":
            # Idempotent skip signal: this handoff was already delivered.
            print(json.dumps({"schema": 1, "id": job["id"],
                              "state": "delivered"}, indent=2))
            return 0
        if not _queue_terminal(job):
            fail(EXIT_TASK, "not_claimable",
                 "job '%s' is %s; only terminal handoffs are claimable"
                 % (args.id, job.get("status")))
        if state == "claimed":
            expires = _parse_aware(handoff.get("claim_expires"))
            if expires and expires > now:
                fail(EXIT_TASK, "claim_conflict",
                     "job '%s' is claimed until %s"
                     % (args.id, handoff.get("claim_expires")))
        elif state != "ready":
            # Unknown/corrupt delivery states fail closed: never claim what
            # the protocol does not recognize (acceptance #11).
            fail(EXIT_TASK, "not_claimable",
                 "job '%s' has unrecognized delivery state %r"
                 % (args.id, state))
        token = secrets.token_hex(8)
        handoff["delivery_state"] = "claimed"
        handoff["claim_token"] = token
        handoff["claim_expires"] = (now + timedelta(seconds=lease_s)).isoformat()
        handoff.setdefault("events", []).append(
            {"ts": now.isoformat(), "kind": "claim"})
        job["updated"] = now.isoformat()
        queue_save(job)
    print(json.dumps({"schema": 1, "id": job["id"], "state": "claimed",
                      "token": token, "lease_s": lease_s}, indent=2))
    return 0


def cmd_queue_ack(args):
    """Acknowledge a claimed handoff: the consumer durably inserted it into
    the conversation. A wrong or expired token fails closed (claim_expired);
    the consumer re-claims after expiry rather than acking blind."""
    via = getattr(args, "via", None) or "notify"
    with state_lock():
        job = queue_load(args.id)
        if not job:
            fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
        handoff = job.get("handoff")
        if not isinstance(handoff, dict):
            fail(EXIT_TASK, "not_claimable",
                 "job '%s' carries no handoff envelope" % args.id)
        now = datetime.now(PACIFIC)
        expires = _parse_aware(handoff.get("claim_expires"))
        valid = (handoff.get("delivery_state") == "claimed"
                 and handoff.get("claim_token") == args.token
                 and expires is not None and expires > now)
        if not valid:
            fail(EXIT_TASK, "claim_expired",
                 "no live claim with that token for '%s'; re-claim after expiry"
                 % args.id)
        handoff["delivery_state"] = "delivered"
        handoff["delivered_via"] = via
        handoff.setdefault("events", []).append(
            {"ts": now.isoformat(), "kind": "ack", "detail": via})
        job["updated"] = now.isoformat()
        queue_save(job)
        # The delivered hint has served its purpose: remove it so stale rows
        # cannot crowd the unread window and starve older ready handoffs.
        # Hints are derived data; the job record stays canonical.
        inbox = load_json(QUEUE_INBOX_PATH, [])
        if isinstance(inbox, list):
            kept = [e for e in inbox if not (
                isinstance(e, dict) and e.get("job_id") == args.id)]
            if len(kept) != len(inbox):
                save_json(QUEUE_INBOX_PATH, kept)
    print(json.dumps({"schema": 1, "id": job["id"], "state": "delivered",
                      "via": via}, indent=2))
    return 0


def cmd_queue_wait(args):
    deadline = time.time() + args.timeout
    while time.time() < deadline:
        job = queue_load(args.id)
        if not job:
            fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
        _queue_assert_readable(job, "wait on", args)
        if _queue_terminal(job):
            if job.get("status") == "succeeded":
                if args.json:
                    print(json.dumps(job, indent=2))
                else:
                    result = job.get("result") or {}
                    print(result.get("reply") or json.dumps(result))
                return 0
            if args.json:
                print(json.dumps(job, indent=2))
            else:
                print("job %s %s: %s" % (args.id, job["status"],
                                         job.get("error") or ""))
            return 1
        time.sleep(0.5)
    fail(EXIT_TASK, "queue_timeout", "job %s did not finish in %ss" %
         (args.id, args.timeout))


def _worker_dead(pid):
    """True only when the process is confirmed gone (ESRCH), not merely
    present-but-ungraceable (EPERM, which reads as alive/unknown)."""
    try:
        os.kill(int(pid or 0), 0)
    except (ValueError, TypeError):
        return True
    except ProcessLookupError:
        return True
    except (PermissionError, OSError):
        return False
    return False


def _worker_recoverable(pid):
    """True when we may safely requeue a leftover running job: no orphan worker
    recorded, a confirmed-dead worker, or one we successfully stopped. False is
    fail-closed (a live/unconfirmed worker must not re-run alongside a
    successor)."""
    if not pid:
        return True
    if _worker_dead(pid):
        return True
    return _terminate_worker(pid)


def _apply_terminal_locked(job, status, error=None):
    """Terminal transition for recovery under a held state lock. Mirrors the
    durable `ready` delivery floor of queue_terminal so a recovered handoff is
    never terminal without delivery state."""
    job["status"] = status
    job["finished"] = now_iso()
    job["error"] = error
    job["pid"] = None
    job["heartbeat"] = None
    job["updated"] = now_iso()
    job.setdefault("events", []).append(
        {"ts": job["updated"], "state": status,
         "message": "runner restart recovery", "error": error})
    handoff = job.get("handoff")
    if isinstance(handoff, dict):
        if handoff.get("delivery_state") in (None, "waiting", "claimed"):
            handoff["delivery_state"] = "ready"
            handoff.setdefault("events", []).append(
                {"ts": now_iso(), "kind": "recover_ready"})
    queue_save(job)
    # Derived inbox hint, mirroring the terminal path, so a recovered terminal
    # handoff stays discoverable exactly once.
    inbox = load_json(QUEUE_INBOX_PATH, [])
    inbox.append({"ts": job["updated"], "job_id": job["id"],
                  "workspace": job.get("workspace", ""),
                  "state": status, "model": job.get("model", ""),
                  "error": job.get("error"), "read": False})
    save_json(QUEUE_INBOX_PATH, _queue_inbox_trim(inbox))


def _reconcile_running_on_start():
    """Reconcile jobs a previous runner left 'running' after a crash/restart.

    Each job is reconciled in ONE lock scope (read + decide + write) so a
    concurrent mutation (a user cancel) is never overwritten by a stale
    requeue. A job whose live worker could not be stopped is terminal-failed,
    never requeued: a surviving worker must not re-run alongside a successor
    or commit stale results to a requeued job."""
    for job_id in [j["id"] for j in queue_all()
                   if j.get("status") == "running"]:
        with state_lock():
            job = queue_load(job_id) or {}
            if not job or job.get("status") != "running":
                continue
            if job.get("cancel_requested"):
                _apply_terminal_locked(job, "cancelled", job.get("error"))
            elif not _worker_recoverable(job.get("pid")):
                _apply_terminal_locked(
                    job, "failed",
                    "runner restart could not confirm worker %r stopped"
                    % job.get("pid"))
            elif int(job.get("attempts", 0)) >= int(job.get("max_attempts", 3)):
                _apply_terminal_locked(
                    job, "failed", "runner restarted after maximum attempts")
            else:
                job["status"] = "queued"
                job["run_after"] = now_iso()
                job["note"] = "requeued after runner restart"
                job["pid"] = None
                job["heartbeat"] = None
                job["updated"] = now_iso()
                job.setdefault("events", []).append(
                    {"ts": job["updated"], "state": "queued",
                     "message": "requeued after runner restart", "error": None})
                queue_save(job)


def cmd_queue_run(args):
    # Install handlers FIRST so an early SIGTERM (during wake_local/recovery,
    # before the loop is entered) exits cleanly with status 0 instead of being
    # killed by the default disposition (return code -15).
    _STOP_REQUESTED.clear()

    def _on_stop(signum, frame):
        # Signal-safe: just flag the loop; workers are stopped there.
        _STOP_REQUESTED.set()

    previous_term = signal.signal(signal.SIGTERM, _on_stop)
    previous_int = signal.signal(signal.SIGINT, _on_stop)
    try:
        os.makedirs(QUEUE_DIR, exist_ok=True)
        lock_fd = os.open(QUEUE_LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print("queue runner already active")
                return 0
            if _STOP_REQUESTED.is_set():
                print("queue runner stopped")
                return 0
            _queue_delivery_recovery()  # takes state_lock itself
            if _STOP_REQUESTED.is_set():
                print("queue runner stopped")
                return 0
            wake_local()  # jobs may target local/LM Link models; JIT loads them
            if _STOP_REQUESTED.is_set():
                print("queue runner stopped")
                return 0
            # Reconcile leftovers from a previous runner: requeue or terminal-fail
            # running jobs under the shared lock, honoring in-flight cancels and
            # never re-running a job whose orphaned worker could not be stopped.
            _reconcile_running_on_start()
            # Housekeeping never blocks a start: a node left running for weeks has
            # to bound its own state, but a retention failure must not take the
            # runner down with it.
            try:
                _queue_retention(lambda msg: print(msg, file=sys.stderr))
            except Exception as exc:  # pragma: no cover - defensive
                print("queue retention skipped: %s" % exc, file=sys.stderr)
            auto_compact_if_due(lambda msg: print(msg, file=sys.stderr))
            idle_until = time.time() + args.idle_timeout
            active = set()
            watcher = QueueWatcher(QUEUE_JOBS_DIR)
            try:
                with concurrent.futures.ThreadPoolExecutor(
                        max_workers=max(1, args.workers)) as pool:
                    try:
                        while True:
                            if _STOP_REQUESTED.is_set():
                                _terminate_active_workers()
                                break
                            _prune_workers()
                            while len(active) < args.workers:
                                try:
                                    job = _queue_claim()
                                except SystemExit as exc:
                                    # load_registry_strict() fails closed with
                                    # SystemExit. A transient registry gap (app
                                    # update replacing the bundle) must not
                                    # kill the runner: letting it escape
                                    # blocks pool shutdown on in-flight
                                    # workers while the runner lock stays
                                    # held, stalling every queued job until
                                    # those workers time out.
                                    print("queue runner: claim refused (exit "
                                          "%s); retrying in 1s" % (exc.code,),
                                          file=sys.stderr)
                                    time.sleep(1.0)
                                    break
                                except Exception as exc:  # pragma: no cover
                                    print("queue runner: claim failed (%s); "
                                          "retrying in 1s" % exc,
                                          file=sys.stderr)
                                    time.sleep(1.0)
                                    break
                                if not job:
                                    break
                                active.add(pool.submit(_queue_run_job, job))
                            if active:
                                done, active = concurrent.futures.wait(
                                    active, timeout=1,
                                    return_when=concurrent.futures.FIRST_COMPLETED)
                                if done:
                                    idle_until = time.time() + args.idle_timeout
                                continue
                            if time.time() >= idle_until:
                                if queue_summary().get("queued", 0) > 0:
                                    idle_until = time.time() + args.idle_timeout
                                    continue
                                break
                            # Periodically refresh provider metadata while idle:
                            # LM Link clients and the open-net catalog TTL.
                            link_clients()
                            schedule_open_net_refresh_if_stale()
                            schedule_copilot_refresh_if_stale()
                            schedule_interaction_review_if_due()
                            schedule_compact_if_due(
                                lambda msg: print(msg, file=sys.stderr))
                            # Idle: sleep until a job file appears (kqueue) or 0.5 s.
                            watcher.wait(0.5)
                    except BaseException:
                        # Never leave the runner lock held while waiting out
                        # long in-flight workers after an unexpected error:
                        # stop them so shutdown (and the lock release) is prompt.
                        _terminate_active_workers(grace=2.0)
                        raise
            finally:
                watcher.close()
            print("queue runner stopped")
            return 0
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
    finally:
        signal.signal(signal.SIGTERM, previous_term)
        signal.signal(signal.SIGINT, previous_int)

def cmd_queue_status(args):
    jobs = [job for job in queue_all() if _queue_readable(job, args)]
    counts = queue_summary(jobs)
    recent_jobs = sorted(jobs, key=lambda j: j.get("updated", ""), reverse=True)[:10]
    recent = [_queue_summary_row(job) for job in recent_jobs]
    if args.json:
        # `home`/`state_dir` let a client find a job's record on disk without
        # re-deriving the router's home logic (checkout vs .app bundle).
        print(json.dumps({"schema": 1, "counts": counts,
                          "home": HOME_DIR, "state_dir": STATE_DIR,
                          "recent": recent}, indent=2))
        return 0
    print("Queue: " + " · ".join("%s=%d" % (k, counts.get(k, 0)) for k in
                                 ("queued", "running", "succeeded", "failed",
                                  "cancelled", "total")))
    for job in recent:
        detail = ((job.get("error") or "")
                  if job.get("status") in ("failed", "cancelled") else "")
        print("  %-14s %-9s %-38s %s" %
              (job["id"], job.get("status", "?"), job.get("model", "?"),
               detail))
    return 0


def cmd_queue_retry(args):
    with state_lock():
        job = queue_load(args.id)
        if not job:
            fail(EXIT_TASK, "queue_not_found", "no queue job '%s'" % args.id)
        _queue_assert_owner(job, "retry", args)
        refusal = _primary_server_refusal(load_registry_strict(),
                                          job.get("model"))
        if refusal:
            fail(EXIT_POLICY, "model_reserved", refusal, model=job.get("model"))
        refusal = blacklist_refusal(job.get("model"))
        if refusal:
            fail(EXIT_POLICY, "model_blacklisted", refusal,
                 model=job.get("model"))
        if job.get("status") not in ("failed", "cancelled"):
            fail(EXIT_FAIL, "queue", "only failed/cancelled jobs can be retried")
        handoff = job.get("handoff")
        delivered_retry = (isinstance(handoff, dict)
                           and handoff.get("delivery_state") == "delivered")
        if delivered_retry:
            # Delivered work retries as a NEW handoff: the old record (and its
            # delivery-log identity) stays immutable, so the consumer's dedup
            # can never suppress the retry's fresh result.
            new_id = "q" + secrets.token_hex(6)
            ts = now_iso()
            clone = dict(job)
            clone.update(id=new_id, status="queued", created=ts, updated=ts,
                         started=None, finished=None, heartbeat=None, pid=None,
                         attempts=0, capacity_retries=0, error=None, result=None,
                         cancel_requested=False, cancel_requested_by=None,
                         note=None, run_after=ts,
                         tried_models=[], autoswitches=0,
                         retry_of=args.id,
                         handoff={"controller": handoff.get("controller", ""),
                                  "requested_delivery":
                                      handoff.get("requested_delivery", "notify"),
                                  "delivery_state": "waiting",
                                  "delivered_via": None,
                                  "events": [{"ts": ts, "kind": "retry_of",
                                              "detail": args.id}]})
            # The clone owns its own payload files: purging the original job
            # must not unlink a retried job's prompt/body. If a copy fails,
            # refuse the retry instead of leaving the clone pointing at the
            # original (or a nonexistent) file.
            copied_paths = []
            for key, suffix in (("prompt_file", ".prompt"),
                                ("body_file", ".json")):
                source = job.get(key)
                if not source:
                    continue
                dest = os.path.join(QUEUE_BODIES_DIR, new_id + suffix)
                try:
                    shutil.copy2(source, dest)
                except OSError as exc:
                    for path in copied_paths:
                        try:
                            os.remove(path)
                        except OSError:
                            pass
                    fail(EXIT_TASK, "queue_retry_payload",
                         "could not copy %s for retry: %s" % (key, exc))
                copied_paths.append(dest)
                clone[key] = dest
            queue_save(clone)
            retry_id = new_id
        else:
            job.update(status="queued", attempts=0, capacity_retries=0,
                       error=None, result=None,
                       started=None, finished=None, heartbeat=None, pid=None,
                       cancel_requested=False, cancel_requested_by=None,
                       note=None, run_after=now_iso(),
                       updated=now_iso())
            if isinstance(handoff, dict):
                # Undelivered handoffs retry in place with a fresh generation.
                handoff["delivery_state"] = "waiting"
                handoff.pop("claim_token", None)
                handoff.pop("claim_expires", None)
                handoff.setdefault("events", []).append(
                    {"ts": now_iso(), "kind": "retry"})
            queue_save(job)
            retry_id = args.id
    started = False
    attach = _queue_runner_attached_requested(getattr(args, "attach_runner", False))
    if not args.no_start:
        started = _queue_ensure_runner(args.workers,
                                       attach=getattr(args, "attach_runner", False))
    payload = {"id": retry_id, "status": "queued", "runner_started": started,
               "runner_attached": attach}
    if started and not attach:
        _lan_warning = _queue_runner_lan_warning()
        if _lan_warning:
            payload["warnings"] = [_lan_warning]
    print(json.dumps(payload, indent=2))
    return 0


def cmd_queue_purge(args):
    cutoff = time.time() - max(0, args.days) * 86400
    removed = 0
    with state_lock():
        for job in queue_all():
            if job.get("status") not in ("succeeded", "failed", "cancelled"):
                continue
            owner = (job.get("workspace") or "").strip()
            if owner and owner != (workspace_label() or "").strip() \
                    and not _queue_operator(args):
                continue
            parsed = _parse_aware(job.get("updated"))
            updated = parsed.timestamp() if parsed else 0
            if updated >= cutoff:
                continue
            for key in ("prompt_file", "body_file"):
                path = job.get(key)
                if path:
                    try:
                        os.remove(path)
                    except OSError:
                        pass
            try:
                os.remove(_queue_path(job["id"]))
            except OSError:
                pass
            removed += 1
    print(json.dumps({"removed": removed}, indent=2))
    return 0


def _forward_child_failure(proc, fallback_kind, passthrough_codes=(3, 6)):
    """Re-emit a child command's structured failure so clients see the real
    error kind/code (e.g. primary_model) instead of an opaque wrapper."""
    detail = (proc.stderr or proc.stdout or "%s failed" % fallback_kind).strip()
    try:
        obj = json.loads(proc.stderr) if proc.stderr else None
        if isinstance(obj, dict) and obj.get("error") \
                and isinstance(obj.get("code"), int):
            fail(obj["code"], obj["error"], detail[:2000])
    except (ValueError, TypeError):
        pass
    fail(proc.returncode if proc.returncode in passthrough_codes else EXIT_FAIL,
         fallback_kind, detail[:2000])


_INTERACT_ARGV_LIMIT = 16384


def cmd_interact(args):
    """Dispatch and enqueue an external-model interaction asynchronously."""
    local_wake = wake_local()
    mobile = mobile_mode(args)
    sensitive = sensitive_mode()
    privacy_domain = getattr(args, "privacy", None) or "wan-allowed"
    # Sensitive mode clamps to trusted-LAN (on-device + fully LAN-only); an
    # explicit this-device stays stricter, and WAN is never admitted.
    if sensitive and privacy_domain != "this-device":
        privacy_domain = "trusted-LAN"
    if getattr(args, "private_only", False) or args.policy == "private":
        privacy_domain = "this-device"
    if args.model:
        refusal = _primary_server_refusal(load_registry_strict(), args.model)
        if refusal:
            fail(EXIT_POLICY, "model_reserved", refusal, model=args.model)
        refusal = blacklist_refusal(args.model)
        if refusal:
            fail(EXIT_POLICY, "model_blacklisted", refusal, model=args.model)
        if sensitive or privacy_domain != "wan-allowed":
            provider, _entry = _registry_model(load_registry_strict(), args.model)
            if not provider or not _entry:
                # Fail closed: a domain we cannot verify is not a domain we
                # may send this model's prompts to.
                fail(EXIT_POLICY, "unknown_model",
                     "cannot verify the privacy domain for unrecognized model: %s"
                     % args.model, model=args.model)
            if provider:
                if sensitive and privacy_domain != "this-device":
                    allowed_here = _sensitive_allows(provider, _entry)
                    refusal = ("model %s is %s; refused by sensitive mode "
                               "(on-device or LAN-only only; WAN blocked)"
                               % (args.model, provider))
                else:
                    allowed_here = _privacy_allows(provider, privacy_domain, _entry)
                    refusal = ("model %s is %s; refused by privacy domain %s"
                               % (args.model, provider, privacy_domain))
                if not allowed_here:
                    fail(EXIT_POLICY, "privacy_domain", refusal)
        warnings = []
        if sensitive and privacy_domain != "this-device":
            _p, _e = _registry_model(load_registry_strict(), args.model)
            if isinstance(_e, dict) and _e.get("privacy") != "local":
                warnings.append(
                    "Sensitive mode: %s is on your LAN, not on this Mac — it is "
                    "allowed as LAN-only, and prompts stay on your local network"
                    % args.model)
        dispatch = {"primary": {"model": args.model}, "fallbacks": [],
                    "policy": args.policy, "profile": {"task_class": classify_task(args.task)},
                    "warnings": warnings}
    else:
        if len((args.task or "")) > _INTERACT_ARGV_LIMIT:
            fail(EXIT_POLICY, "task_too_large",
                 "--task is %d chars (max %d); use --prompt/--prompt-stdin "
                 "for a large payload" % (len(args.task or ""),
                                           _INTERACT_ARGV_LIMIT))
        dargs = [sys.executable, "-B", os.path.abspath(__file__), "dispatch",
                 "--task", args.task, "--complexity", args.complexity,
                 "--policy", args.policy, "--risk", args.risk, "--json"]
        if args.needs:
            dargs += ["--needs", args.needs]
        if getattr(args, "privacy", None):
            dargs += ["--privacy", args.privacy]
        if args.private_only:
            dargs.append("--private-only")
        if mobile:
            dargs.append("--mobile")
        if args.workspace:
            dargs += ["--workspace", args.workspace]
        proc = subprocess.run(dargs, capture_output=True, text=True)
        if proc.returncode != 0:
            _forward_child_failure(proc, "interact_dispatch")
        dispatch = json.loads(proc.stdout)
    primary = dispatch["primary"]["model"]
    fallbacks = [f["model"] for f in dispatch.get("fallbacks", [])][:3]
    why = ((dispatch.get("primary") or {}).get("rationale")
           or "explicit model requested")
    qargs = [sys.executable, "-B", os.path.abspath(__file__), "queue", "submit",
             "--model", primary, "--json", "--dispatch-why", why]
    if getattr(args, "attach_runner", False):
        qargs.append("--attach-runner")
    if fallbacks:
        qargs += ["--fallback-models", ",".join(fallbacks)]
    # The mobile instruction is added by the worker (`--mobile`) rather than
    # baked into the payload, so every queued mobile job — interact or direct
    # queue submit — receives it exactly once.
    _tmp_prompt = None
    if args.body_file:
        qargs += ["--body-file", args.body_file]
    elif args.prompt_file:
        qargs += ["--prompt-file", args.prompt_file]
    else:
        # Large payloads (or --prompt-stdin) travel by file, never by argv, so
        # a multi-hundred-KB prompt cannot hit ARG_MAX on the submit hop.
        prompt_text = (sys.stdin.read() if getattr(args, "prompt_stdin", False)
                       else "") or args.prompt or args.task
        # Every prompt takes the private-file hop; argv (ps/diagnostics) must
        # never carry task text, however short.
        fd, _tmp_prompt = tempfile.mkstemp(prefix="interact_", suffix=".prompt")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(prompt_text)
        qargs += ["--prompt-file", _tmp_prompt]
    if getattr(args, "schedule", None):
        qargs += ["--schedule", args.schedule]
    qargs += ["--priority", args.priority,
              "--max-attempts", str(args.max_attempts),
              "--retry-backoff", str(args.retry_backoff),
              # Autoswitch context: the queue re-dispatches the same payload
              # with these when a model fails.
              "--dispatch-task", (args.task or "")[:300],
              "--complexity", args.complexity,
              "--policy", args.policy,
              "--risk", args.risk]
    if getattr(args, "needs", None):
        qargs += ["--needs", args.needs]
    if getattr(args, "privacy", None):
        qargs += ["--privacy", args.privacy]
    if getattr(args, "private_only", False):
        qargs.append("--private-only")
    # Only forward an explicit timeout: otherwise `queue submit` resolves the
    # default from the model's location (much longer for LAN/local models).
    if getattr(args, "timeout", None) is not None:
        qargs += ["--timeout", str(args.timeout)]
    if mobile:
        # Keep the phone marker on the job so the hosted-only default cap is
        # resolved at execution time, after any autoswitch/fallback. An
        # explicit --max-output-tokens below still wins on every provider.
        qargs.append("--mobile")
    if args.max_output_tokens is not None:
        qargs += ["--max-output-tokens", str(args.max_output_tokens)]
    if getattr(args, "thinking_budget", None) is not None:
        qargs += ["--thinking-budget", str(args.thinking_budget)]
    if getattr(args, "no_thinking", False):
        qargs.append("--no-thinking")
    if args.idempotency_key:
        qargs += ["--idempotency-key", args.idempotency_key]
    if args.workspace:
        qargs += ["--workspace", args.workspace]
    if getattr(args, "controller", None) is not None or \
            getattr(args, "delivery", None) is not None:
        qargs += ["--controller", _submit_controller(args),
                  "--delivery", args.delivery or "notify"]
    if args.no_start:
        qargs.append("--no-start")
    try:
        qproc = subprocess.run(qargs, capture_output=True, text=True)
    finally:
        if _tmp_prompt:
            try:
                os.unlink(_tmp_prompt)
            except OSError:
                pass
    if qproc.returncode != 0:
        _forward_child_failure(qproc, "interact_queue", passthrough_codes=(6,))
    qjob = json.loads(qproc.stdout)
    job_id = qjob["id"]
    handoff_out = qjob.get("handoff")
    payload = {
        "schema": 1, "protocol": "dispatcher",
        "interaction_id": job_id, "job_id": job_id,
        "status": qjob.get("status", "queued"),
        "state": qjob.get("status", "queued"),
        "model": primary, "fallbacks": fallbacks, "why": why,
        "local_wake": local_wake,
        "policy": dispatch.get("policy", args.policy),
        "profile": dispatch.get("profile", {}),
        "task_class": qjob.get("task_class"),
        "thinking_budget": qjob.get("thinking_budget"),
        "thinking_explicit": bool(qjob.get("thinking_explicit", False)),
        "mobile": mobile,
        "warnings": dispatch.get("warnings", []),
        # The envelope lets clients surface an honored fallback (the
        # ":fallback:<mode>" marker) without a second round-trip.
        **({"handoff": handoff_out} if handoff_out else {}),
        "poll": {
            "status": "python3 router.py queue get --id %s --json" % job_id,
            "updates": "python3 router.py queue updates --id %s --json" % job_id,
            "watch": "python3 router.py queue watch --id %s" % job_id,
            "wait": "python3 router.py queue wait --id %s --json" % job_id,
        },
    }
    print(json.dumps(payload, indent=2))
    return 0



# ---------- strict bounds (hard caps; fail closed) ----------
#
# Bounds are admission control, not accounting: they run before a request is
# issued and refuse it (exit 2) instead of letting the ledger learn afterwards.
# Defaults are deliberately low enough to stop a runaway loop but high enough
# for a working day; config.json "bounds" overrides any of them, including
# per-family overrides under "families".
DEFAULT_BOUNDS = {
    "daily_requests": 400,
    "hourly_requests": 80,
    "requests_per_minute": 30,
    "daily_tokens": 400000,
    # No generic token-throughput ceiling: this process routes calls to
    # providers with different capacities. Set an explicit global or family
    # value only when it is grounded in the deployment's measured capacity.
    "tokens_per_minute": None,
    "monthly_spend_usd": 2.0,
    "duplicate_limit": 3,
    "duplicate_window_s": 120,
    "families": {},
    "daily_token_caps": {},
}
BOUND_KEYS = ("daily_requests", "hourly_requests", "requests_per_minute",
              "daily_tokens", "tokens_per_minute", "monthly_spend_usd",
              "duplicate_limit", "duplicate_window_s")
LEASE_PATH = os.path.join(STATE_DIR, "leases.json")
LEASE_SECONDS = 180


def _normalize_daily_token_caps(raw):
    """Per-class daily token cap switches. Missing = on; false = off."""
    out = {}
    if not isinstance(raw, dict):
        return out
    for key, value in raw.items():
        if not isinstance(key, str) or not isinstance(value, bool):
            continue
        k = key.strip().lower()
        if k:
            out[k] = value
    return out


def bounds_config():
    """Master config wins; the skill-local config is a fallback."""
    for path in (CONFIG_PATH, os.path.join(SKILL_DIR, "config.json")):
        cfg = load_json(path, {})
        blk = cfg.get("bounds") if isinstance(cfg, dict) else None
        if isinstance(blk, dict):
            merged = dict(DEFAULT_BOUNDS)
            for k, v in blk.items():
                if k not in ("families", "daily_token_caps"):
                    merged[k] = v
            merged["families"] = dict(blk.get("families") or {})
            merged["daily_token_caps"] = _normalize_daily_token_caps(
                blk.get("daily_token_caps"))
            return merged
    merged = dict(DEFAULT_BOUNDS)
    merged["families"] = {}
    merged["daily_token_caps"] = {}
    return merged


def _family_caps(bounds, family):
    caps = {k: bounds.get(k) for k in BOUND_KEYS}
    over = (bounds.get("families") or {}).get(family) or {}
    for k in BOUND_KEYS:
        if isinstance(over, dict) and k in over:
            caps[k] = over[k]
    return caps


def _day_families(state, day):
    return ((state.get("days") or {}).get(day) or {}).get("families") or {}


def month_spend(state, today=None):
    today = today or pacific_today()
    prefix = today[:7]
    total = 0.0
    for day, bucket in (state.get("days") or {}).items():
        if not str(day).startswith(prefix):
            continue
        for fe in (bucket.get("families") or {}).values():
            total += float(fe.get("cost_usd") or 0.0)
    return round(total, 6)


LOCAL_CLASS = "local"
LOCAL_CLASS_ALIASES = (LOCAL_CLASS, "this-mac")
LOCAL_CLASSES = frozenset(LOCAL_CLASS_ALIASES)
LAN_CLASS = "lan"
# Own-hardware tiers: models on This Mac or on a LAN-only host. They are
# limited only by the hardware itself (context, memory, throughput), never by
# the shared request/token/spend caps that gate hosted providers.
EXEMPT_CLASSES = frozenset(LOCAL_CLASSES | {LAN_CLASS})

# Model classes the Settings switch can turn on/off for the daily token cap.
# Local and LAN are always exempt and deliberately absent; `all` is a master
# switch stored beside these keys, not a class.
DAILY_TOKEN_CAP_CLASSES = (
    "gemini", "copilot", "lmstudio-cloud", "huggingface", "openrouter",
    "nvidia", "groq", "cerebras", "together", "mistral", "github",
    "provider", "llamaswap",
)
GEMINI_FAMILIES = frozenset({
    "gemini-flash", "gemini-flash-lite", "gemini-pro", "gemini-other",
    "gemma4-api",
})


def _cap_class_for(family, klass=None):
    """The daily-token-cap class for one request or accounting bucket."""
    family = (family or "").strip().lower()
    if family == "copilot":
        return "copilot"
    if family == "lmstudio-cloud":
        return "lmstudio-cloud"
    if family in GEMINI_FAMILIES:
        return "gemini"
    if klass:
        k = str(klass).strip().lower()
        return LOCAL_CLASS if k in LOCAL_CLASSES else k
    if family in ("lmstudio-local", "llamaswap"):
        return family
    if family == "open-net":
        return "provider"
    return family or "provider"


def daily_token_cap_enabled(bounds, family, klass=None):
    """Whether the daily token cap applies to this family/class.

    Default on. `bounds.daily_token_caps.all = false` disables the cap for
    every class; `<class> = false` disables it for one class. Request,
    per-minute rate, monthly spend and loop-guard bounds are unaffected."""
    raw = bounds.get("daily_token_caps") if isinstance(bounds, dict) else None
    caps = _normalize_daily_token_caps(raw)
    if caps.get("all") is False:
        return False
    return caps.get(_cap_class_for(family, klass)) is not False


def daily_token_caps_snapshot(bounds):
    """JSON-safe view of the per-class switches for the app and `bounds`."""
    raw = bounds.get("daily_token_caps") if isinstance(bounds, dict) else None
    caps = _normalize_daily_token_caps(raw)
    values = {name: caps.get(name, True) for name in DAILY_TOKEN_CAP_CLASSES}
    for key, value in caps.items():
        if key != "all" and key not in values:
            values[key] = value
    return {"all": caps.get("all", True),
            "classes": list(DAILY_TOKEN_CAP_CLASSES),
            "values": values}


def _bounded_family_totals(f):
    """Requests and tokens for ONE family that belong to a bounded tier.

    Local and LAN-only are own-hardware tiers: they are exempt from every
    bound and must never consume headroom that a bounded tier needs. `by_class`
    is the precise measure; a bucket written before class accounting existed is
    counted as bounded, because a bounded tier must never silently gain
    headroom."""
    req = tok = 0
    by_class = f.get("by_class") or {}
    if by_class:
        for name, bucket in by_class.items():
            if name in EXEMPT_CLASSES:
                continue
            req += int(bucket.get("requests") or 0)
            tok += int(bucket.get("in") or 0) + int(bucket.get("out") or 0)
    else:
        req += int(f.get("requests") or 0)
        tok += int(f.get("input_tokens") or 0) + int(f.get("output_tokens") or 0)
    return req, tok


def _capped_family_tokens(f, bounds, family):
    """Bounded tokens for ONE family whose class still has a daily token cap."""
    by_class = f.get("by_class") or {}
    if by_class:
        total = 0
        for name, bucket in by_class.items():
            if name in EXEMPT_CLASSES or not isinstance(bucket, dict):
                continue
            if not daily_token_cap_enabled(bounds, family, name):
                continue
            total += int(bucket.get("in") or 0) + int(bucket.get("out") or 0)
        return total
    if not daily_token_cap_enabled(bounds, family, None):
        return 0
    return int(f.get("input_tokens") or 0) + int(f.get("output_tokens") or 0)


def _capped_family_input_tokens(f, bounds, family):
    """Bounded input tokens for ONE family whose class still has a daily cap."""
    by_class = f.get("by_class") or {}
    if by_class:
        total = 0
        for name, bucket in by_class.items():
            if name in EXEMPT_CLASSES or not isinstance(bucket, dict):
                continue
            if not daily_token_cap_enabled(bounds, family, name):
                continue
            total += int(bucket.get("in") or 0)
        return total
    if not daily_token_cap_enabled(bounds, family, None):
        return 0
    return int(f.get("input_tokens") or 0)


def _family_daily_token_cap_enabled(bounds, family, fe):
    """True while at least one bounded class in the family still has a cap.

    A mixed family (for example open-net with Hugging Face off and Groq on)
    must not be reported as wholly uncapped: its capped classes still count
    toward the strict daily-token bound."""
    by_class = fe.get("by_class") or {}
    bounded = [name for name in by_class if name not in EXEMPT_CLASSES]
    if bounded:
        return any(daily_token_cap_enabled(bounds, family, name)
                   for name in bounded)
    return daily_token_cap_enabled(bounds, family, None)


def _nonlocal_totals(fams):
    """Requests and tokens across all families that belong to bounded tiers."""
    req = tok = 0
    for f in fams.values():
        r, t = _bounded_family_totals(f)
        req += r
        tok += t
    return req, tok


def _iso_in_window(ts, since):
    try:
        return datetime.fromisoformat(ts) >= since
    except (TypeError, ValueError):
        return False


def _recent_calls(f, since):
    """Requests recorded for one family at/after `since` (aware Pacific).

    A bucket can mix exempt (own-hardware) and bounded classes: LM Link peers
    are classed `lmstudio-cloud` but share `lmstudio-local` with on-device
    models. Prefer per-class timestamps so an exempt class never cancels or
    consumes a bounded class's rolling window; legacy buckets without class
    timestamps fall back to the family list minus the exempt day count."""
    bc = f.get("by_class")
    if isinstance(bc, dict) and bc:
        bounded = [b for name, b in bc.items()
                   if name not in EXEMPT_CLASSES and isinstance(b, dict)]
        if bounded and any("call_times" in b for b in bounded):
            return sum(1 for b in bounded
                       for ts in (b.get("call_times") or [])
                       if _iso_in_window(ts, since))
        stamps = sum(1 for ts in (f.get("call_times") or [])
                     if _iso_in_window(ts, since))
        exempt = sum(int((bc.get(name) or {}).get("requests") or 0)
                     for name in EXEMPT_CLASSES)
        return max(0, stamps - exempt)
    return sum(1 for ts in (f.get("call_times") or [])
               if _iso_in_window(ts, since))


def _recent_tokens(f, since):
    """Input tokens recorded for one family at/after `since` (aware Pacific).

    Mixed buckets use bounded-class token timestamps when present, matching
    `_recent_calls`."""
    def _sum(entries):
        total = 0
        for entry in entries or []:
            try:
                if datetime.fromisoformat(entry["ts"]) >= since:
                    total += int(entry.get("n") or 0)
            except (TypeError, ValueError, KeyError):
                continue
        return total

    bc = f.get("by_class")
    if isinstance(bc, dict) and bc:
        bounded = [b for name, b in bc.items()
                   if name not in EXEMPT_CLASSES and isinstance(b, dict)]
        if not bounded:
            return 0
        if any("token_times" in b for b in bounded):
            return sum(_sum(b.get("token_times")) for b in bounded)
    return _sum(f.get("token_times"))


def _rate_retry_after(stamps, now, window_s=60.0):
    """Seconds until the oldest stamp leaves a rolling window (min 1)."""
    if not stamps:
        return 1.0
    return round(max(1.0, window_s - (now - min(stamps)).total_seconds() + 1.0), 1)


def bounds_snapshot(state, family, est_tokens=0, day=None, klass=None):
    """Headroom for one admission decision. Caller holds state_lock.

    Bounds are layered:
      * per-family envelopes — `daily_requests`, `hourly_requests`,
        `requests_per_minute`, `daily_tokens` and `tokens_per_minute` apply to
        the family's own bounded usage, so one provider's burn cannot lock out
        another provider;
      * rolling minute windows — `requests_per_minute` / `tokens_per_minute`
        brake a burst before it becomes a daily overrun;
      * shared monthly spend — `monthly_spend_usd` stays global (it is a
        wallet cap, not a provider allowance).
    The global `requests_today`/`tokens_today` keys stay in `used` so callers
    and `bounds` output can still see total bounded traffic."""
    day = day or pacific_today()
    bounds = bounds_config()
    caps = _family_caps(bounds, family)
    fams = _day_families(state, day)
    fam = fams.get(family) or {}
    total_req, total_tok = _nonlocal_totals(fams)
    exempt = klass in EXEMPT_CLASSES
    if exempt:
        # Exempt by design: local and LAN-only models are limited only by the
        # hardware itself (context, memory, throughput) — never by a shared
        # request, token or spend cap.
        exempt_tier = "local" if klass in LOCAL_CLASSES else klass
        return {
            "ok": True, "reason": "", "family": family, "exempt": exempt_tier,
            "caps": caps,
            "used": {"requests_today": total_req, "requests_hour": 0,
                     "tokens_today": total_tok,
                     "family_requests": int(fam.get("requests") or 0),
                     "family_requests_hour": 0,
                     "family_tokens_today": int(fam.get("input_tokens") or 0)
                        + int(fam.get("output_tokens") or 0),
                     "family_requests_min": 0, "family_tokens_min": 0,
                     "month_spend_usd": month_spend(state, day)},
            "estimated_input_tokens": int(est_tokens or 0),
        }
    fam_req, fam_tok = _bounded_family_totals(fam)
    cap_on = daily_token_cap_enabled(bounds, family, klass)
    cap_tok = _capped_family_tokens(fam, bounds, family)
    now = datetime.now(PACIFIC)
    hour_ago = now - timedelta(hours=1)
    minute_ago = now - timedelta(minutes=1)
    hourly = sum(_recent_calls(f, hour_ago) for f in fams.values())
    fam_hour = _recent_calls(fam, hour_ago)
    fam_min_req = _recent_calls(fam, minute_ago)
    fam_min_tok = _recent_tokens(fam, minute_ago)
    spend = month_spend(state, day)
    snap = {
        "ok": True, "reason": "", "family": family,
        "caps": caps,
        "daily_token_cap_enabled": cap_on,
        "used": {"requests_today": total_req, "requests_hour": hourly,
                 "tokens_today": total_tok,
                 "family_requests": fam_req,
                 "family_requests_hour": fam_hour,
                 "family_tokens_today": fam_tok,
                 "family_tokens_capped": cap_tok,
                 "family_requests_min": fam_min_req,
                 "family_tokens_min": fam_min_tok,
                 "month_spend_usd": spend},
        "estimated_input_tokens": int(est_tokens or 0),
    }
    snap["enforced"] = True
    for key, used, label in (
            ("daily_requests", fam_req, "daily request cap"),
            ("hourly_requests", fam_hour, "hourly request cap")):
        cap = caps.get(key)
        if cap is None:
            continue
        # Zero is a hard stop, not "unlimited": a cap you can only honour by
        # never calling is exactly what a strict bound should do.
        if int(cap) <= 0 or int(used) >= int(cap):
            snap["ok"] = False
            snap["reason"] = "%s reached (%d of %d)" % (label, used, cap)
            return snap
    if cap_on:
        cap = caps.get("daily_tokens")
        if cap is not None:
            used = cap_tok + int(est_tokens or 0)
            if int(cap) <= 0 or int(used) >= int(cap):
                snap["ok"] = False
                snap["reason"] = "daily token cap reached (%d of %d)" \
                    % (used, cap)
                return snap

    # Rolling minute windows: brake bursts before they become daily overruns.
    rpm = caps.get("requests_per_minute")
    if rpm is not None and (int(rpm) <= 0 or fam_min_req + 1 > int(rpm)):
        stamps = []
        for ts in fam.get("call_times") or []:
            try:
                dt = datetime.fromisoformat(ts)
            except (TypeError, ValueError):
                continue
            if dt >= minute_ago:
                stamps.append(dt)
        snap["ok"] = False
        snap["retry_after_s"] = _rate_retry_after(stamps, now)
        snap["reason"] = "request rate limit reached (%d of %d requests/min)" \
            % (fam_min_req + 1, int(rpm))
        return snap
    tpm = caps.get("tokens_per_minute")
    est = int(est_tokens or 0)
    if tpm is not None and (int(tpm) <= 0 or fam_min_tok + est > int(tpm)):
        stamps = []
        for entry in fam.get("token_times") or []:
            try:
                dt = datetime.fromisoformat(entry["ts"])
            except (TypeError, ValueError, KeyError):
                continue
            if dt >= minute_ago:
                stamps.append(dt)
        snap["ok"] = False
        snap["retry_after_s"] = _rate_retry_after(stamps, now)
        snap["reason"] = "token rate limit reached (%d of %d tokens/min)" \
            % (fam_min_tok + est, int(tpm))
        return snap

    monthly = caps.get("monthly_spend_usd")
    if monthly is not None:
        if float(monthly) <= 0 or float(spend) >= float(monthly):
            snap["ok"] = False
            snap["reason"] = ("monthly spend cap reached ($%.4f of $%.2f); raise bounds.monthly_spend_usd "
                              "to allow more paid calls" % (spend, monthly))
            return snap
    return snap


def enforce_bounds(family, est_tokens=0, klass=None):
    """Refuse the call when a hard bound is met. Exit 2, like quota.

    The own-hardware classes (`local`, legacy `this-mac`, and LAN-only `lan`)
    are exempt: they answer to the hardware's own context and throughput,
    nothing else."""
    with state_lock():
        snap = bounds_snapshot(load_state(), family, est_tokens, klass=klass)
    if not snap["ok"]:
        extra = {"family": family, "bounds": snap}
        if snap.get("retry_after_s"):
            extra["retry_after_s"] = snap["retry_after_s"]
        fail(EXIT_QUOTA, "bounds", snap["reason"], **extra)
    return snap


# ---------- duplicate-request loop guard ----------
#
# A runaway loop retries the same request over and over. The per-minute rate
# limits are the general brake; this catches the pathological case (the same
# payload sent repeatedly within a short window) before it consumes a single
# provider token. It is keyed on a hash of the request payload, not the
# prompt alone, so the prompt text never lands in state.
LOOP_GUARD_MAX_KEYS = 200


def request_fingerprint(family, model, payload):
    """Opaque stable hash of one provider request for loop detection."""
    blob = json.dumps({"f": family, "m": model, "b": payload},
                      sort_keys=True, default=str)
    return hashlib.sha256(blob.encode("utf-8")).hexdigest()


def _loop_guard_caps(bounds, family):
    caps = _family_caps(bounds, family)
    try:
        limit = int(caps.get("duplicate_limit"))
    except (TypeError, ValueError):
        limit = DEFAULT_BOUNDS["duplicate_limit"]
    try:
        window = float(caps.get("duplicate_window_s"))
    except (TypeError, ValueError):
        window = DEFAULT_BOUNDS["duplicate_window_s"]
    if window <= 0:
        window = float(DEFAULT_BOUNDS["duplicate_window_s"])
    return limit, window


def _loop_guard_bucket(state, family, window_s, now_epoch):
    """Prune and return one family's fingerprint -> [timestamps] map."""
    buckets = state.get("recent_requests")
    if not isinstance(buckets, dict):
        buckets = {}
        state["recent_requests"] = buckets
    bucket = buckets.get(family)
    if not isinstance(bucket, dict):
        bucket = {}
    cutoff = now_epoch - window_s
    pruned = {}
    for fp, stamps in bucket.items():
        keep = []
        for stamp in stamps or []:
            try:
                value = float(stamp)
            except (TypeError, ValueError):
                continue
            if value > cutoff:
                keep.append(value)
        if keep:
            pruned[fp] = keep
    if len(pruned) > LOOP_GUARD_MAX_KEYS:
        ordered = sorted(pruned.items(), key=lambda kv: max(kv[1]),
                         reverse=True)
        pruned = dict(ordered[:LOOP_GUARD_MAX_KEYS])
    buckets[family] = pruned
    return pruned


def enforce_loop_guard(family, fingerprint, klass=None):
    """Refuse an identical request repeated past the loop-guard limit.

    `duplicate_limit` identical payloads are allowed within
    `duplicate_window_s`; the next is refused (exit 2, kind `loop_guard`) with
    `retry_after_s`. `duplicate_limit: 0` disables the guard — the one
    documented exception to the strict-bounds rule that 0 means zero. Own-
    hardware classes (local/LAN) stay exempt like every other bound."""
    if klass in EXEMPT_CLASSES:
        return
    bounds = bounds_config()
    limit, window_s = _loop_guard_caps(bounds, family)
    if limit <= 0:
        return
    now_epoch = time.time()
    with state_lock():
        st = load_state()
        bucket = _loop_guard_bucket(st, family, window_s, now_epoch)
        seen = list(bucket.get(fingerprint) or [])
        if len(seen) >= limit:
            retry = max(1.0, window_s - (now_epoch - min(seen)) + 1.0)
            fail(EXIT_QUOTA, "loop_guard",
                 "duplicate request loop guard tripped (%d identical requests "
                 "in %.0fs; limit %d)" % (len(seen), window_s, limit),
                 family=family, retry_after_s=round(retry, 1),
                 duplicate_count=len(seen), duplicate_limit=limit,
                 window_s=window_s)
        seen.append(now_epoch)
        bucket[fingerprint] = seen
        save_json(STATE_PATH, st)


def load_leases():
    data = load_json(LEASE_PATH, {"version": 1, "leases": {}})
    if not isinstance(data, dict) or not isinstance(data.get("leases"), dict):
        return {"version": 1, "leases": {}}
    return data


def link_served_note(reg):
    """Why `private` found nothing: the only models are served by LM Link.

    A linked device is a relay (privacy cloud), so a policy that requires this
    Mac can never select one. Saying that beats "no eligible models"."""
    rows = [m for m in ((reg.get("lmstudio-local") or {}).get("models") or [])
            if isinstance(m, dict) and m.get("device_id")]
    if not rows:
        return ""
    labels = sorted({str(m.get("device") or m.get("device_id")) for m in rows})
    return ("; no model is hosted on this Mac — %d model(s) are served by "
            "LM Link device(s): %s" % (len(rows), ", ".join(labels[:3])))


def cmd_bounds(args):
    updates = []
    for spec in (getattr(args, "daily_token_cap", None) or []):
        if "=" not in spec:
            fail(EXIT_POLICY, "bad_daily_token_cap",
                 "expected CLASS=on|off, got %r" % spec)
        target, raw = spec.split("=", 1)
        target = target.strip().lower()
        raw = raw.strip().lower()
        if target != "all" and target not in DAILY_TOKEN_CAP_CLASSES:
            fail(EXIT_POLICY, "bad_daily_token_cap",
                 "unknown model class %r (valid: all, %s)"
                 % (target, ", ".join(DAILY_TOKEN_CAP_CLASSES)))
        if raw in ("on", "true", "1", "yes", "enable", "enabled"):
            value = True
        elif raw in ("off", "false", "0", "no", "disable", "disabled"):
            value = False
        else:
            fail(EXIT_POLICY, "bad_daily_token_cap",
                 "expected on or off for %s, got %r" % (target, raw))
        updates.append((target, value))
    if updates:
        def _mutate(cfg):
            blk = cfg.get("bounds") if isinstance(cfg.get("bounds"), dict) else {}
            caps = _normalize_daily_token_caps(blk.get("daily_token_caps"))
            for target, value in updates:
                caps[target] = value
            blk["daily_token_caps"] = caps
            cfg["bounds"] = blk
        _config_write_locked(_mutate)

    with state_lock():
        state = load_state()
        bounds = bounds_config()
        today_fams = _day_families(state, pacific_today())
        families = sorted(set(list((bounds.get("families") or {}).keys())
                              + list(today_fams.keys())
                              + ["lmstudio-local", "open-net", "gemini-flash"]))
        report = {"enforced": True,
                  "month_spend_usd": month_spend(state),
                  "daily_token_caps": daily_token_caps_snapshot(bounds),
                  "families": {}}
        for fam in families:
            fe = today_fams.get(fam) or {}
            bounded = sorted(name for name in (fe.get("by_class") or {})
                             if name not in EXEMPT_CLASSES)
            klass = bounded[0] if len(bounded) == 1 else None
            snap = bounds_snapshot(state, fam, klass=klass)
            snap["daily_token_caps"] = {
                name: daily_token_cap_enabled(bounds, fam, name)
                for name in (bounded or [_cap_class_for(fam)])}
            report["families"][fam] = snap
    if args.json:
        print(json.dumps(report, indent=2))
        return 0
    caps_state = report["daily_token_caps"]
    print("Strict bounds — request, rate, spend and loop caps are always "
          "enforced; daily token caps: %s"
          % ("ALL OFF" if not caps_state["all"] else "per-class (see Settings)"))
    print("  daily token cap switches: %s"
          % ", ".join("%s=%s" % (name, "on" if enabled else "off")
                      for name, enabled in caps_state["values"].items()))
    exempt_usage = {label: {"requests": 0, "tokens": 0}
                    for label in (LOCAL_CLASS, LAN_CLASS)}
    with state_lock():
        for bucket in _day_families(load_state(), pacific_today()).values():
            bc = bucket.get("by_class") or {}
            for name in EXEMPT_CLASSES:
                b = bc.get(name) or {}
                label = LOCAL_CLASS if name in LOCAL_CLASSES else name
                exempt_usage[label]["requests"] += int(b.get("requests") or 0)
                exempt_usage[label]["tokens"] += (
                    int(b.get("in") or 0) + int(b.get("out") or 0))
    for label, used in exempt_usage.items():
        print("  %-16s EXEMPT (own hardware) — %d req, %d tok today — only the "
              "model's own context/throughput limits apply"
              % (label, used["requests"], used["tokens"]))
    for fam, snap in report["families"].items():
        caps, used = snap["caps"], snap["used"]
        cap_note = "" if snap.get("daily_token_cap_enabled", True) \
            else "  [daily token cap OFF]"
        print("  %-16s family day %d/%s req  %d/%s tok  hour %d/%s  min %d/%s req  %d/%s tok   | global day %d req  %d tok  spend $%.4f/$%s%s"
              % (fam, used["family_requests"], caps.get("daily_requests"),
                 used["family_tokens_today"], caps.get("daily_tokens"),
                 used.get("family_requests_hour", 0), caps.get("hourly_requests"),
                 used.get("family_requests_min", 0), caps.get("requests_per_minute"),
                 used.get("family_tokens_min", 0), caps.get("tokens_per_minute"),
                 used["requests_today"], used["tokens_today"],
                 used["month_spend_usd"], caps.get("monthly_spend_usd"), cap_note))
    return 0


def resolve_model_class(reg, model, family=None):
    """Taxonomy class for one model id, or None when it cannot be resolved.

    Shared by `authorize` and the app's post-turn `log`: both must classify a
    session-managed model the same way so the per-class buckets in the ledger
    (`by_class`) stay consistent with the family totals.
    """
    model = (model or "").strip()
    if not model:
        return None
    # Registry first, then the live `lms ls` overlay: a model this Mac serves
    # today may exist only in the overlay, and it must still be recognised as
    # local or LAN (exempt) rather than hosted (bounded).
    candidates = [(p, m) for p in ("lmstudio-local", "lmstudio-cloud", "gemini",
                                   "open-net", "llamaswap", "copilot")
                  for m in (reg.get(p) or {}).get("models", [])]
    candidates += [("lmstudio-local", e) for e in
                   (load_json(os.path.join(STATE_DIR, "local_inventory.json"),
                              {}).get("entries") or [])]

    def _names(m):
        return [str(m.get(k) or "") for k in ("api_model", "id", "name")]

    for provider, m in candidates:
        names = [n for n in _names(m) if n]
        # Exact first, then a segment match: registry ids are path-qualified and
        # a caller may hold only the short name. Matching must stay anchored —
        # a loose `endswith` let a stray "x" inherit a local model's exemption.
        def matches(candidate: str) -> bool:
            if candidate == model:
                return True
            if len(model) < 4:
                return False
            tail = model.rsplit("/", 1)[-1]
            return (candidate.rsplit("/", 1)[-1] == tail
                    or candidate.endswith(":" + model)
                    or candidate.endswith("/" + model))

        if any(matches(n) for n in names):
            return model_class(
                provider, m,
                _llamaswap_server_by_id(m.get("server"))
                if provider == "llamaswap" else None)
    if family == "copilot":
        # GitHub Copilot's model catalog is dynamic per GitHub account (the app
        # fetches it from the API), so there is no static registry row to match.
        # It is a hosted provider: authorize under the standard hosted bounds
        # instead of failing closed as unknown_model.
        return "provider"
    return None


def cmd_authorize(args):
    """Authorize one session-managed turn (the app executes it).

    This is the gate that makes 'all calls go through the dispatcher' true for
    models the app holds in its own LM Studio session: without a live lease the
    app is not allowed to start the turn, and the lease is refused when a bound
    or quota is met. Usage is reported back afterwards with `log`.
    """
    family = (args.family or "lmstudio-local").strip()
    model = (args.model or "").strip()
    reg = load_registry_strict()
    klass = resolve_model_class(reg, model, family=family)
    if not klass:
        # Fail closed: a lease for a model we cannot identify is a lease to call
        # anything at all.
        fail(EXIT_POLICY, "unknown_model",
             "authorize refuses a model it cannot resolve to a registry or live "
             "entry: %r" % model, model=model)
    snap = enforce_bounds(family, args.tokens or 0, klass=klass)
    limits = (reg.get("quota_limits") or {}).get(family)
    # Check and book under one lock: two concurrent sessions that each pass the
    # headroom check separately can over-admit the same cap.
    with state_lock():
        st = load_state()
        if limits:
            ok, reason, retry = check_quota(st, family, limits,
                                            input_tokens=args.tokens or 0,
                                            klass=klass)
            if not ok:
                fail(EXIT_QUOTA, "quota", reason, family=family,
                     retry_after_s=retry)
        # The request slot belongs to this workspace as well: the app's
        # post-turn token log is tokens-only (it must not book the request
        # twice), so without the workspace here the workspace ledger would
        # show tokens with zero requests.
        record_call(st, family, 0, 0, klass=klass,
                    ws=args.workspace or workspace_label())
        save_json(STATE_PATH, st)
    now = datetime.now(PACIFIC)
    lease = {
        "id": secrets.token_hex(8),
        "family": family,
        "model": model,
        "workspace": args.workspace or workspace_label(),
        "granted": now.isoformat(),
        "expires": (now + timedelta(seconds=LEASE_SECONDS)).isoformat(),
        "status": "granted",
    }
    with state_lock():
        data = load_leases()
        data["leases"][lease["id"]] = lease
        # Keep the lease journal small: a day of turns is plenty to audit.
        if len(data["leases"]) > 500:
            for key in sorted(data["leases"],
                              key=lambda k: data["leases"][k].get("granted", ""))[:100]:
                data["leases"].pop(key, None)
        save_json(LEASE_PATH, data)
    payload = {"ok": True, "lease": lease["id"], "family": family,
               "model": model, "expires_in": LEASE_SECONDS,
               "bounds": snap}
    if args.json:
        print(json.dumps(payload))
    else:
        print(lease["id"])
    return 0


# ---------- LAN dispatcher peers (SSH-only, LAN-only, background) ----------
#
# Dispatcher nodes on the same LAN share a sanitized snapshot of model
# information, statistics and reviews. Transport is the configured SSH client
# (stdin JSON in, stdout JSON out) — never a listening port. No dispatcher port
# is ever bound to the LAN.
#
# Every connection is LAN-only by construction: before a socket is opened the
# SSH target's hostname must be a loopback/private literal or a LAN-only name
# (`.local`, `.lan`, `.home.arpa`), and it must resolve to at least one
# loopback/RFC1918/link-local/ULA address. Only that LAN address is used — the
# connection is pinned to it (`-o HostName=`), with ProxyCommand/ProxyJump/
# forwarding disabled, so no WAN address (global IPv6, public DNS answer,
# tunnel) can be selected. A WAN target or WAN-only name is refused before any
# name lookup or connection.
#
# Nothing here contains prompts, task text, workspace names, API keys or file
# paths. Incoming snapshots are sanitized to an allowlist and cached in their
# own file (`lan_peers.json`): they never mutate local registry, inventory,
# usage, evals or routing state.

LAN_PEERS_PATH = os.path.join(STATE_DIR, "lan_peers.json")
LAN_PEERS_NODE_PATH = os.path.join(STATE_DIR, "lan_peer_node.json")
LAN_PEERS_LOCK_PATH = os.path.join(STATE_DIR, "lan_peers.lock")
LAN_PEERS_PID_PATH = os.path.join(STATE_DIR, "lan_peers.pid")
LAN_PEERS_LOG_PATH = os.path.join(STATE_DIR, "lan_peers.log")
LAN_PEERS_PROTOCOL = "cowcat-lan-peer/1"
LAN_PEERS_SCHEMA = 1
LAN_PEERS_DEFAULT_INTERVAL = 60.0
LAN_PEERS_FAIL_BACKOFF = 900.0
LAN_PEERS_MAX_BYTES = 512 * 1024
LAN_PEERS_MAX_MODELS = 200
LAN_PEERS_MAX_FITNESS_MODELS = 100
LAN_PEERS_MAX_REVIEWS = 200
LAN_PEERS_MAX_PEERS = 32
LAN_PEERS_TTL_SECONDS = 30 * 86400
LAN_PEERS_SSH_BIN = "/usr/bin/ssh"
LAN_PEERS_SYNC_LOCK = threading.Lock()



def _lan_peers_option_bool(value, default=True):
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        low = value.strip().lower()
        if low in ("1", "true", "yes", "on"):
            return True
        if low in ("0", "false", "no", "off"):
            return False
    return default


def _lan_peers_config():
    cfg = load_json(CONFIG_PATH, {})
    lp = cfg.get("lan_peers") if isinstance(cfg, dict) else None
    lp = lp if isinstance(lp, dict) else {}
    enabled = _lan_peers_option_bool(lp.get("enabled", True))
    if (os.environ.get("COWCAT_AI_LAN_PEERS") or "").strip().lower() in (
            "0", "false", "no", "off"):
        enabled = False
    hosts = []
    for h in (lp.get("hosts") or []):
        if isinstance(h, str):
            h = h.strip()
            if h and not any(ch.isspace() for ch in h) and not h.startswith("-"):
                if h not in hosts:
                    hosts.append(h)
    try:
        interval = float(lp.get("interval_seconds", LAN_PEERS_DEFAULT_INTERVAL))
    except (TypeError, ValueError):
        interval = LAN_PEERS_DEFAULT_INTERVAL
    interval = min(3600.0, max(5.0, interval))
    name = lp.get("name")
    name = name.strip()[:100] if isinstance(name, str) and name.strip() else None
    return {"enabled": bool(enabled), "hosts": hosts,
            "auto_discover": _lan_peers_option_bool(lp.get("auto_discover", True)),
            "interval": interval, "name": name}


def _lan_peer_self_node_id():
    """Stable opaque node id in the dispatcher state (never a secret)."""
    def valid(data):
        return (isinstance(data, dict) and isinstance(data.get("id"), str)
                and bool(re.fullmatch(r"[A-Za-z0-9_-]{8,64}", data["id"])))
    data = load_json(LAN_PEERS_NODE_PATH, None)
    if valid(data):
        return data["id"]
    candidate = {"id": secrets.token_hex(8), "created": now_iso()}
    os.makedirs(STATE_DIR, exist_ok=True)
    tmp = LAN_PEERS_NODE_PATH + ".%d.tmp" % os.getpid()
    try:
        fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(candidate, f)
            f.flush()
            os.fsync(f.fileno())
        try:
            os.link(tmp, LAN_PEERS_NODE_PATH)   # atomic create-if-absent
        except FileExistsError:
            pass
    except OSError:
        pass
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    # Another process may have won the race; its complete file is authoritative.
    for _ in range(20):
        data = load_json(LAN_PEERS_NODE_PATH, None)
        if valid(data):
            return data["id"]
        time.sleep(0.02)
    try:
        save_json(LAN_PEERS_NODE_PATH, candidate)
    except OSError:
        pass
    return candidate["id"]


def lan_peer_self_node():
    cfg = _lan_peers_config()
    name = cfg["name"] or socket.gethostname() or "dispatcher node"
    return {"id": _lan_peer_self_node_id(), "name": name[:100]}


def _lan_peer_app_version():
    """App bundle CFBundleShortVersionString when running from cowcat.ai.app."""
    try:
        import plistlib
        contents = os.path.dirname(os.path.dirname(SKILL_DIR))
        if not contents.endswith(".app/Contents"):
            return None
        with open(os.path.join(contents, "Info.plist"), "rb") as fh:
            info = plistlib.load(fh)
        value = info.get("CFBundleShortVersionString")
        return str(value)[:24] if value else None
    except Exception:  # noqa: BLE001 - identity metadata is best-effort
        return None


# --- snapshot build (what this node shares) ---

def _lan_peer_str(value, limit=200):
    if isinstance(value, str):
        value = value.strip()
        if value:
            return value[:limit]
    return None


def _lan_peer_num(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)) and value == value and abs(value) != float("inf"):
        return value
    return None


def _lan_peer_sanitize_model(entry):
    """Allowlisted model fields only: no file paths, URLs, or credentials."""
    if not isinstance(entry, dict):
        return None
    model_id = _lan_peer_str(entry.get("id"), 200)
    if not model_id:
        return None
    out = {"id": model_id}
    # `device` is deliberately absent: LM Link device names identify a user's
    # hardware and are not needed to route a peer's work.
    for key, limit in (("api_model", 200), ("name", 200),
                       ("provider", 40), ("capability_class", 30),
                       ("speed", 30), ("privacy", 30), ("tier", 30),
                       ("server", 64), ("class", 30)):
        value = _lan_peer_str(entry.get(key), limit)
        if value:
            out[key] = value
    context = _lan_peer_num(entry.get("context"))
    if context is not None and context >= 0:
        out["context"] = int(context)
    mc = _lan_peer_num(entry.get("max_concurrency"))
    if mc is not None and mc >= 0:
        out["max_concurrency"] = int(mc)
    caps = entry.get("capabilities")
    if isinstance(caps, dict):
        clean = {k: bool(caps[k]) for k in
                 ("text", "vision", "tools", "json", "stream")
                 if isinstance(caps.get(k), bool)}
        if clean:
            out["capabilities"] = clean
    strengths = entry.get("strengths")
    if isinstance(strengths, list):
        clean = [s for s in (_lan_peer_str(v, 30) for v in strengths[:8]) if s]
        if clean:
            out["strengths"] = clean
    return out


def _lan_peer_local_models():
    models = []
    seen = set()
    for entry in local_inventory_overlay():
        if len(models) >= LAN_PEERS_MAX_MODELS:
            break
        if not isinstance(entry, dict):
            continue
        row = _lan_peer_sanitize_model(dict(entry, provider="lmstudio-local"))
        if row and row["id"] not in seen:
            seen.add(row["id"])
            models.append(row)
    for entry in llamaswap_inventory_overlay():
        if len(models) >= LAN_PEERS_MAX_MODELS:
            break
        if not isinstance(entry, dict):
            continue
        row = _lan_peer_sanitize_model(dict(entry, provider="llamaswap"))
        if row and row["id"] not in seen:
            seen.add(row["id"])
            models.append(row)
    return models


def _lan_peer_usage_stats():
    """Per-family totals across the ledger's days. No workspace labels, no
    per-call timestamps, no token-time series."""
    state = load_json(STATE_PATH, {})
    days = state.get("days") if isinstance(state, dict) else None
    if not isinstance(days, dict):
        return {}
    out = {}
    for day_key in sorted(k for k in days.keys() if isinstance(k, str))[-30:]:
        day = days.get(day_key)
        families = day.get("families") if isinstance(day, dict) else None
        if not isinstance(families, dict):
            continue
        for fam, fe in families.items():
            if not isinstance(fam, str) or fam.startswith("_") \
                    or not isinstance(fe, dict):
                continue
            row = out.setdefault(fam[:60], {
                "requests": 0, "input_tokens": 0, "output_tokens": 0,
                "cost_usd": 0.0, "notional_usd": 0.0})
            row["requests"] += int(_lan_peer_num(fe.get("requests")) or 0)
            row["input_tokens"] += int(_lan_peer_num(fe.get("input_tokens")) or 0)
            row["output_tokens"] += int(_lan_peer_num(fe.get("output_tokens")) or 0)
            row["cost_usd"] = round(
                row["cost_usd"] + float(_lan_peer_num(fe.get("cost_usd")) or 0), 6)
            row["notional_usd"] = round(
                row["notional_usd"] + float(_lan_peer_num(fe.get("notional_usd")) or 0), 6)
    return out


def _lan_peer_fitness_stats():
    """Decayed per-model, per-task-class outcome statistics (aggregates)."""
    d = fitness_load()
    models = d.get("models") if isinstance(d, dict) else None
    if not isinstance(models, dict):
        return {}
    ranked = sorted(
        ((str(name), entry) for name, entry in models.items()
         if isinstance(entry, dict)),
        key=lambda kv: -len(kv[1].get("events") or []))[:LAN_PEERS_MAX_FITNESS_MODELS]
    out = {}
    for name, entry in ranked:
        classes = []
        for ev in entry.get("events") or []:
            if not isinstance(ev, dict):
                continue
            tc = _lan_peer_str(ev.get("task_class") or "chat", 30)
            if tc and tc not in classes:
                classes.append(tc)
        row = {}
        for tc in classes[:12]:
            stats = _fitness_stats_entry(canonical_model(name), entry, tc)
            if not stats.get("n"):
                continue
            row[tc] = {k: stats.get(k) for k in
                       ("n", "weight", "success", "empty_rate",
                        "truncation_rate", "retries_per_job",
                        "p50_latency", "p95_latency")}
        if row:
            out[canonical_model(name)[:200]] = row
    return out


def _lan_peer_queue_stats():
    try:
        counts = queue_summary()
    except Exception:  # noqa: BLE001 - queue may be unreadable; share nothing
        return {}
    out = {}
    for key in ("queued", "running", "succeeded", "failed", "cancelled", "total"):
        value = _lan_peer_num(counts.get(key))
        if value is not None:
            out[key] = int(value)
    return out


def _lan_peer_reviews():
    """Model quality reviews (evals): rating + outcome only. Never the
    free-text note, workspace label, or task id."""
    evals = load_json(EVALS_PATH, [])
    if not isinstance(evals, list):
        return []
    out = []
    for e in evals:
        if not isinstance(e, dict):
            continue
        model = _lan_peer_str(canonical_model(e.get("model") or ""), 200)
        if not model:
            continue
        row = {"model": model}
        ts = _lan_peer_str(e.get("ts"), 40)
        if ts:
            row["ts"] = ts
        tc = _lan_peer_str(e.get("task_class"), 30)
        if tc:
            row["task_class"] = tc
        if isinstance(e.get("success"), bool):
            row["success"] = e["success"]
        q = e.get("quality")
        if isinstance(q, int) and not isinstance(q, bool) and 1 <= q <= 5:
            row["quality"] = q
        out.append(row)
    return out[-LAN_PEERS_MAX_REVIEWS:]


def _lan_peer_cap_snapshot(snapshot):
    """Bound a snapshot's size; returns None when it cannot fit."""
    encoded = json.dumps(snapshot).encode("utf-8")
    if len(encoded) <= LAN_PEERS_MAX_BYTES:
        return snapshot
    snapshot["reviews"] = snapshot.get("reviews", [])[-50:]
    stats = snapshot.get("statistics")
    if isinstance(stats, dict) and isinstance(stats.get("fitness"), dict):
        stats["fitness"] = dict(list(stats["fitness"].items())[:50])
    if len(json.dumps(snapshot).encode("utf-8")) <= LAN_PEERS_MAX_BYTES:
        return snapshot
    snapshot["models"] = snapshot.get("models", [])[:100]
    if len(json.dumps(snapshot).encode("utf-8")) <= LAN_PEERS_MAX_BYTES:
        return snapshot
    return None


def lan_peer_self_snapshot():
    node = lan_peer_self_node()
    node["dispatcher_version"] = _dispatcher_version()
    app_version = _lan_peer_app_version()
    if app_version:
        node["app_version"] = app_version
    snap = {
        "schema": LAN_PEERS_SCHEMA,
        "protocol": LAN_PEERS_PROTOCOL,
        "node": node,
        "generated": now_iso(),
        "models": _lan_peer_local_models(),
        "statistics": {
            "usage": _lan_peer_usage_stats(),
            "fitness": _lan_peer_fitness_stats(),
            "queue": _lan_peer_queue_stats(),
        },
        "reviews": _lan_peer_reviews(),
    }
    return _lan_peer_cap_snapshot(snap) or snap


def _lan_peer_sanitize_snapshot(payload):
    """Validate + allowlist-sanitize a peer snapshot before it is stored."""
    if not isinstance(payload, dict):
        return None
    if payload.get("schema") != LAN_PEERS_SCHEMA \
            or payload.get("protocol") != LAN_PEERS_PROTOCOL:
        return None
    node = payload.get("node")
    if not isinstance(node, dict):
        return None
    node_id = _lan_peer_str(node.get("id"), 64)
    if not node_id or not re.fullmatch(r"[A-Za-z0-9_-]{8,64}", node_id):
        return None
    clean_node = {"id": node_id,
                  "name": _lan_peer_str(node.get("name"), 100) or "dispatcher node"}
    for key, limit in (("dispatcher_version", 24), ("app_version", 24)):
        value = _lan_peer_str(node.get(key), limit)
        if value:
            clean_node[key] = value
    models = []
    seen = set()
    raw_models = payload.get("models")
    for entry in (raw_models if isinstance(raw_models, list) else [])[:LAN_PEERS_MAX_MODELS]:
        row = _lan_peer_sanitize_model(entry)
        if row and row["id"] not in seen:
            seen.add(row["id"])
            models.append(row)
    stats = payload.get("statistics") if isinstance(payload.get("statistics"), dict) else {}
    usage = {}
    raw_usage = stats.get("usage")
    if isinstance(raw_usage, dict):
        for fam, row in list(raw_usage.items())[:64]:
            fam = _lan_peer_str(fam, 60)
            if not fam or not isinstance(row, dict):
                continue
            usage[fam] = {k: (_lan_peer_num(row.get(k)) or 0) for k in
                          ("requests", "input_tokens", "output_tokens",
                           "cost_usd", "notional_usd")}
    fitness = {}
    raw_fit = stats.get("fitness")
    if isinstance(raw_fit, dict):
        for model, classes in list(raw_fit.items())[:LAN_PEERS_MAX_FITNESS_MODELS]:
            model = _lan_peer_str(canonical_model(model), 200)
            if not model or not isinstance(classes, dict):
                continue
            c_out = {}
            for tc, vals in list(classes.items())[:12]:
                tc = _lan_peer_str(tc, 30)
                if not tc or not isinstance(vals, dict):
                    continue
                c_out[tc] = {k: _lan_peer_num(vals.get(k)) for k in
                             ("n", "weight", "success", "empty_rate",
                              "truncation_rate", "retries_per_job",
                              "p50_latency", "p95_latency")}
            if c_out:
                fitness[model] = c_out
    queue = {}
    raw_q = stats.get("queue")
    if isinstance(raw_q, dict):
        for key in ("queued", "running", "succeeded", "failed",
                    "cancelled", "total"):
            value = _lan_peer_num(raw_q.get(key))
            if value is not None:
                queue[key] = int(value)
    reviews = []
    raw_reviews = payload.get("reviews")
    for e in (raw_reviews if isinstance(raw_reviews, list) else [])[-LAN_PEERS_MAX_REVIEWS:]:
        if not isinstance(e, dict):
            continue
        model = _lan_peer_str(canonical_model(e.get("model") or ""), 200)
        if not model:
            continue
        row = {"model": model}
        ts = _lan_peer_str(e.get("ts"), 40)
        if ts:
            row["ts"] = ts
        tc = _lan_peer_str(e.get("task_class"), 30)
        if tc:
            row["task_class"] = tc
        if isinstance(e.get("success"), bool):
            row["success"] = e["success"]
        q = e.get("quality")
        if isinstance(q, int) and not isinstance(q, bool) and 1 <= q <= 5:
            row["quality"] = q
        reviews.append(row)
    clean = {"schema": LAN_PEERS_SCHEMA, "protocol": LAN_PEERS_PROTOCOL,
             "node": clean_node, "models": models,
             "statistics": {"usage": usage, "fitness": fitness, "queue": queue},
             "reviews": reviews}
    generated = _lan_peer_str(payload.get("generated"), 40)
    if generated:
        clean["generated"] = generated
    capped = _lan_peer_cap_snapshot(clean)
    # A truncated snapshot must still be JSON-safe before it is stored: reject
    # NaN/inf or anything unserializable rather than persisting a poisoned peer
    # record that later reads cannot decode.
    try:
        json.loads(json.dumps(capped, allow_nan=False))
    except (TypeError, ValueError):
        return None
    return capped


# --- peer state (received snapshots in their own cache) ---

def _lan_peers_state_load():
    data = load_json(LAN_PEERS_PATH, None)
    if not isinstance(data, dict):
        data = {}
    peers = data.get("peers") if isinstance(data.get("peers"), dict) else {}
    hosts = data.get("hosts") if isinstance(data.get("hosts"), dict) else {}
    return {"schema": 1, "updated": data.get("updated"),
            "self": data.get("self") if isinstance(data.get("self"), dict) else {},
            "peers": peers, "hosts": hosts}


def _lan_peers_store_peer(state, snapshot, via):
    node = snapshot.get("node") if isinstance(snapshot, dict) else None
    if not isinstance(node, dict) or not node.get("id"):
        return False
    if node["id"] == _lan_peer_self_node_id():
        return False
    state["peers"][node["id"]] = {
        "node": node,
        "via": via or "ssh",
        "seen": now_iso(),
        "models": snapshot.get("models") or [],
        "statistics": snapshot.get("statistics") or {},
        "reviews": snapshot.get("reviews") or [],
    }
    return True


def _lan_peers_prune(state):
    cutoff = time.time() - LAN_PEERS_TTL_SECONDS
    for pid in list(state["peers"]):
        rec = state["peers"].get(pid)
        seen = rec.get("seen") if isinstance(rec, dict) else None
        try:
            if datetime.fromisoformat(seen).timestamp() < cutoff:
                state["peers"].pop(pid, None)
        except (TypeError, ValueError):
            state["peers"].pop(pid, None)
    if len(state["peers"]) > LAN_PEERS_MAX_PEERS:
        ordered = sorted(state["peers"].items(),
                         key=lambda kv: (kv[1] or {}).get("seen") or "")
        for pid, _ in ordered[:len(state["peers"]) - LAN_PEERS_MAX_PEERS]:
            state["peers"].pop(pid, None)


def _lan_peer_write_self(state):
    node = lan_peer_self_node()
    state["self"] = {"id": node["id"], "name": node["name"],
                     "dispatcher_version": _dispatcher_version(),
                     "updated": now_iso()}


# --- SSH transport: LAN-only by construction ---

def _lan_peer_ssh_available():
    return os.path.isfile(LAN_PEERS_SSH_BIN) and os.access(LAN_PEERS_SSH_BIN, os.X_OK)


def _lan_peer_ssh_env():
    # Only what ssh needs to find config/keys. Never API keys or project env.
    allow = ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG",
             "LC_ALL", "LC_CTYPE", "SSH_AUTH_SOCK")
    env = {k: os.environ[k] for k in allow if k in os.environ}
    env.setdefault("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
    return env


def _is_lan_ip_address(ip_text):
    """True only for loopback/RFC1918/link-local/ULA literals (same ranges
    as `_host_is_lan`; CGNAT/Tailscale 100.64/10 is WAN)."""
    try:
        ip = ipaddress.ip_address(str(ip_text).strip().strip("[]"))
    except ValueError:
        return False
    mapped = getattr(ip, "ipv4_mapped", None)
    if mapped is not None:
        ip = mapped
    return any(ip in net for net in _LAN_NETWORKS if net.version == ip.version)


def _is_ip_literal(text):
    try:
        ipaddress.ip_address(str(text).strip().strip("[]"))
        return True
    except ValueError:
        return False


def _ssh_g(alias, timeout=5):
    """Effective ssh config for an alias (`ssh -G` is local only: no network)."""
    try:
        proc = subprocess.run([LAN_PEERS_SSH_BIN, "-G", alias],
                              stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=timeout,
                              env=_lan_peer_ssh_env())
    except Exception:  # noqa: BLE001
        return None
    if proc.returncode != 0:
        return None
    info = {"identityfile": []}
    for line in proc.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) != 2:
            continue
        key, value = parts[0].lower(), parts[1].strip()
        if key == "identityfile":
            info["identityfile"].append(value)
        elif key not in info:
            info[key] = value
    return info


def _resolve_lan_ssh_target(candidate):
    """Resolve an SSH alias/host to a validated LAN-only target.

    Returns a target dict, or {"error": reason}. No socket is opened here,
    and no DNS/mDNS lookup happens unless the configured hostname itself is a
    LAN-only literal/suffix."""
    if not _lan_peer_ssh_available():
        return {"error": "ssh_unavailable"}
    candidate = (candidate or "").strip()
    if (not candidate or len(candidate) > 253 or candidate.startswith("-")
            or any(ch in candidate for ch in " \t\r\n'\"\\;$&|`<>()")):
        return {"error": "invalid_host"}
    info = _ssh_g(candidate)
    if not info:
        return {"error": "ssh_config_unreadable"}
    hostname = (info.get("hostname") or "").strip()
    if not hostname:
        return {"error": "no_hostname"}
    # Refuse WAN hostnames BEFORE any name lookup.
    if not _host_is_lan(hostname):
        return {"error": "not_lan_host", "hostname": hostname}
    if _is_ip_literal(hostname):
        ips = [hostname.strip("[]")]
    else:
        try:
            rows = socket.getaddrinfo(hostname, None, type=socket.SOCK_STREAM)
        except OSError:
            return {"error": "unresolvable", "hostname": hostname}
        ips = []
        for row in rows:
            addr = str(row[4][0])
            if addr not in ips:
                ips.append(addr)
    if not ips:
        return {"error": "unresolvable", "hostname": hostname}
    # Only a LAN address is ever connected to. mDNS also returns a host's
    # global IPv6 addresses; those are dropped, never selected. A name that
    # resolves to no LAN address at all is refused as WAN.
    lan_ips = [ip for ip in ips if _is_lan_ip_address(ip)]
    if not lan_ips:
        return {"error": "resolved_wan", "hostname": hostname}
    ordered = [ip for ip in lan_ips if ":" not in ip] \
        + [ip for ip in lan_ips if ":" in ip]
    try:
        port = int(info.get("port") or 22)
    except (TypeError, ValueError):
        port = 22
    if not (1 <= port <= 65535):
        port = 22
    user = _lan_peer_str(info.get("user"), 64)
    return {"alias": candidate, "hostname": hostname, "ip": ordered[0],
            "port": port, "user": user}


def _lan_peer_ssh_options(target):
    opts = [
        "-o", "BatchMode=yes",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "UserKnownHostsFile=" + os.path.expanduser("~/.ssh/known_hosts"),
        "-o", "ConnectTimeout=4",
        # Pin the connection to the validated LAN address, never re-resolve.
        "-o", "HostName=" + target["ip"],
        "-o", "HostKeyAlias=" + target["hostname"],
        "-o", "Port=%d" % int(target["port"]),
        # Nothing may relay, forward, or execute locally.
        "-o", "ProxyCommand=none",
        "-o", "ProxyJump=none",
        "-o", "ControlMaster=no",
        "-o", "ControlPath=none",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
        "-o", "ClearAllForwardings=yes",
        "-o", "PermitLocalCommand=no",
        "-o", "RequestTTY=no",
        "-o", "RemoteCommand=none",
    ]
    if target.get("user"):
        opts += ["-o", "User=" + target["user"]]
    return opts


# Remote snippet is fixed text (no interpolation of external input): find a
# python and the dispatcher router, then run one peer verb over stdin/stdout.
_LAN_PEER_REMOTE_SNIPPET = (
    'for PY in /Applications/cowcat.ai.app/Contents/Resources/python/bin/python3 '
    '/opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do '
    '[ -x "$PY" ] && break; done; '
    'SEEN=""; '
    'for R in /Applications/cowcat.ai.app/Contents/Resources/Dispatcher/router.py '
    '"$HOME/cowcat.ai/Dispatcher/router.py" '
    '"$HOME/.lmstudio/skills/dispatcher/router.py" '
    '"$HOME/.lmstudio/skills/model-router/router.py" '
    '"$HOME/.local/share/cowcat.ai/dispatcher/router.py" '
    '"$HOME/.config/cowcat.ai/dispatcher/router.py" '
    '/opt/cowcat.ai/dispatcher/router.py; do '
    'SEEN="$SEEN $R"; [ -f "$R" ] && break; done; '
    'if [ ! -x "$PY" ] || [ ! -f "$R" ]; then '
    'echo "cowcat-no-dispatcher python=$PY searched:$SEEN" >&2; exit 127; fi; '
    'exec "$PY" -B "$R" peers %s --json'
)


def _lan_peer_remote_command(subcommand):
    # `ssh host cmd` runs cmd through the remote user's login shell; jaspurr
    # uses fish. The snippet is fixed text with no single quotes, so wrapping
    # it in `sh -c '...'` makes any remote login shell run the POSIX script.
    return "sh -c '" + (_LAN_PEER_REMOTE_SNIPPET % subcommand) + "'"


def _ssh_peer_exec(target, remote_command, stdin_bytes=None, timeout=8.0):
    """Run one SSH remote-exec call against a validated LAN target.

    stdout must be a single JSON document, bounded by LAN_PEERS_MAX_BYTES."""
    if not _is_lan_ip_address(target.get("ip")):
        return {"ok": False, "error": "non_lan_target"}
    alias = str(target.get("alias") or "")
    # ssh parses a leading '-' as an option: refuse it outright and keep the
    # '--' sentinel so a hostile alias can never smuggle -oProxyCommand.
    if not alias or alias.startswith("-") or any(c.isspace() for c in alias):
        return {"ok": False, "error": "bad_alias"}
    cmd = [LAN_PEERS_SSH_BIN] + _lan_peer_ssh_options(target) \
        + ["--", alias, remote_command]
    kwargs = {"capture_output": True, "timeout": timeout,
              "env": _lan_peer_ssh_env()}
    try:
        if stdin_bytes is not None:
            proc = subprocess.run(cmd, input=stdin_bytes, **kwargs)
        else:
            proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, **kwargs)
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "timeout"}
    except OSError as exc:
        return {"ok": False, "error": "ssh_spawn: %s" % exc}
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", "replace").strip().replace("\n", " ")[:240]
        # A host without the dispatcher installed is not a fault: say so, so
        # peers status can stop reporting it as a broken connection.
        if proc.returncode == 127 and (
                "cowcat-no-dispatcher" in err or "dispatcher router not found" in err):
            return {"ok": False, "error": "no_dispatcher", "detail": err}
        return {"ok": False, "error": "ssh_%d: %s" % (proc.returncode, err)}
    if len(proc.stdout) > LAN_PEERS_MAX_BYTES:
        return {"ok": False, "error": "oversized_response"}
    try:
        return {"ok": True, "json": json.loads(proc.stdout.decode("utf-8"))}
    except (ValueError, UnicodeDecodeError):
        return {"ok": False, "error": "bad_json"}


def _ssh_config_host_aliases():
    """Unambiguous plain-shell Host aliases from ~/.ssh/config.

    Wildcard patterns and aliases that define a proxy/jump/forward/RemoteCommand
    (session launchers such as a mobile TTY) are skipped: they are not shell
    hosts and must not be driven by a background sync."""
    path = os.path.expanduser("~/.ssh/config")
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            lines = fh.readlines()
    except OSError:
        return []
    aliases = []
    current = []
    blocked = False

    def flush():
        if current and not blocked:
            for alias in current:
                if alias not in aliases:
                    aliases.append(alias)

    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if re.match(r"^host\s+", line, re.I):
            flush()
            current = []
            blocked = False
            for token in line.split()[1:]:
                if any(c in token for c in "*?!"):
                    continue
                if token.lower() in ("", "none"):
                    continue
                current.append(token)
        elif re.match(r"^(remotecommand|proxyjump|proxycommand|localforward|"
                      r"remoteforward|dynamicforward|include)\b", line, re.I):
            blocked = True
        elif re.match(r"^requesttty\s+(yes|force)\b", line, re.I):
            blocked = True
    flush()
    return aliases


def _lan_peer_candidates(cfg):
    out = []

    def add(host):
        host = (host or "").strip()
        if host and host not in out and not host.startswith("-"):
            out.append(host)

    for host in cfg.get("hosts") or []:
        add(host)
    if cfg.get("auto_discover"):
        for alias in _ssh_config_host_aliases():
            add(alias)
    return out


def _lan_peer_sync_target(target, our_snapshot):
    """Pull the peer's snapshot and push ours over two short SSH calls."""
    result = {"host": target["alias"], "hostname": target.get("hostname"),
              "ip": target.get("ip"), "ok": False, "pulled": False,
              "pushed": False, "error": None, "snapshot": None}
    pull = _ssh_peer_exec(target, _lan_peer_remote_command("snapshot"))
    if pull.get("ok"):
        clean = _lan_peer_sanitize_snapshot(pull.get("json"))
        if clean:
            result["pulled"] = True
            result["snapshot"] = clean
        else:
            result["error"] = "invalid_snapshot"
    else:
        result["error"] = pull.get("error") or "pull_failed"
    payload = json.dumps(our_snapshot).encode("utf-8")
    if len(payload) <= LAN_PEERS_MAX_BYTES:
        push = _ssh_peer_exec(target, _lan_peer_remote_command("ingest"),
                              stdin_bytes=payload)
        if push.get("ok") and isinstance(push.get("json"), dict) \
                and push["json"].get("stored"):
            result["pushed"] = True
        elif not result["error"]:
            result["error"] = "push_failed: %s" % (push.get("error") or "rejected")
    if result["pulled"]:
        result["ok"] = True
        result["error"] = None
    elif result["pushed"]:
        result["ok"] = True
    return result


def lan_peer_sync_once(force=False, hosts=None):
    """One LAN peer sync pass. Never raises; network I/O happens outside
    the state lock. Never opens a listening port."""
    cfg = _lan_peers_config()
    if not cfg["enabled"]:
        return {"schema": 1, "enabled": False, "hosts": [], "peer_count": 0}
    if not _lan_peer_ssh_available():
        return {"schema": 1, "enabled": True, "ssh": False,
                "hosts": [], "peer_count": 0}
    if not LAN_PEERS_SYNC_LOCK.acquire(timeout=20 if force else 0):
        return {"schema": 1, "enabled": True, "skipped": "busy",
                "hosts": [], "peer_count": 0}
    try:
        our_snapshot = lan_peer_self_snapshot()
        state = _lan_peers_state_load()
        explicit = list(hosts) if hosts is not None else list(cfg["hosts"])
        if hosts is not None:
            # An explicit `--host` restricts this run to those hosts.
            candidates = []
            for host in hosts:
                if host not in candidates:
                    candidates.append(host)
        else:
            candidates = _lan_peer_candidates(cfg)
        now = time.time()
        results = []
        to_try = []
        local_user = (os.environ.get("USER") or "").strip()
        for candidate in candidates:
            target = _resolve_lan_ssh_target(candidate)
            if "error" in target:
                results.append({"host": candidate, "ok": False,
                                "pulled": False, "pushed": False,
                                "error": target.get("error"),
                                "hostname": target.get("hostname")})
                continue
            # Auto-discovered aliases that log in as a different account
            # (restricted model-only users) are not this node's dispatcher.
            if candidate not in explicit and local_user \
                    and target.get("user") and target["user"] != local_user:
                continue
            if not force and candidate not in explicit:
                rec = state["hosts"].get(candidate)
                if isinstance(rec, dict) and rec.get("ok") is False:
                    try:
                        last = datetime.fromisoformat(rec.get("last_attempt") or "").timestamp()
                        if now - last < LAN_PEERS_FAIL_BACKOFF:
                            continue
                    except (TypeError, ValueError):
                        pass
            to_try.append(target)
        if to_try:
            workers = min(6, max(1, len(to_try)))
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                futures = [pool.submit(_lan_peer_sync_target, t, our_snapshot)
                           for t in to_try]
                for fut in concurrent.futures.as_completed(futures):
                    try:
                        results.append(fut.result())
                    except Exception as exc:  # noqa: BLE001 - one bad host never stops sync
                        results.append({"host": "?", "ok": False, "error": str(exc)})
        with state_lock():
            state = _lan_peers_state_load()
            _lan_peer_write_self(state)
            for res in results:
                host = res.get("host")
                if not host or host == "?":
                    continue
                rec = state["hosts"].setdefault(host, {})
                rec["last_attempt"] = now_iso()
                if res.get("hostname"):
                    rec["hostname"] = res.get("hostname")[:200]
                if res.get("ip"):
                    rec["ip"] = res.get("ip")[:64]
                rec["ok"] = bool(res.get("ok"))
                if res.get("ok"):
                    rec["last_ok"] = rec["last_attempt"]
                rec["error"] = (res.get("error") or "")[:200]
                snap = res.get("snapshot")
                if snap and _lan_peers_store_peer(state, snap, via=rec.get("alias") or host):
                    rec["node_id"] = (snap.get("node") or {}).get("id")
            _lan_peers_prune(state)
            state["updated"] = now_iso()
            save_json(LAN_PEERS_PATH, state)
            peer_count = len(state["peers"])
        public = [{"host": r.get("host"), "ok": bool(r.get("ok")),
                   "pulled": bool(r.get("pulled")), "pushed": bool(r.get("pushed")),
                   "error": r.get("error")} for r in results]
        return {"schema": 1, "enabled": True, "synced": now_iso(),
                "hosts": public, "peer_count": peer_count}
    finally:
        LAN_PEERS_SYNC_LOCK.release()


def lan_peer_status_summary(full=False):
    cfg = _lan_peers_config()
    state = _lan_peers_state_load()
    node = lan_peer_self_node()
    peers = []
    for pid, rec in sorted(state["peers"].items()):
        if not isinstance(rec, dict):
            continue
        node_info = rec.get("node") if isinstance(rec.get("node"), dict) else {}
        stats = rec.get("statistics") if isinstance(rec.get("statistics"), dict) else {}
        models = rec.get("models") if isinstance(rec.get("models"), list) else []
        reviews = rec.get("reviews") if isinstance(rec.get("reviews"), list) else []
        item = {
            "id": pid,
            "name": node_info.get("name") or "dispatcher node",
            "via": rec.get("via"),
            "seen": rec.get("seen"),
            "dispatcher_version": node_info.get("dispatcher_version"),
            "app_version": node_info.get("app_version"),
            "models": len(models),
            "model_ids": [m.get("id") for m in models if isinstance(m, dict)],
            "reviews": len(reviews),
            "usage_families": len(stats.get("usage") or {}),
            "fitness_models": len(stats.get("fitness") or {}),
            "queue": stats.get("queue") or {},
        }
        if full:
            item["snapshot"] = {"models": models, "statistics": stats,
                                "reviews": reviews}
        peers.append(item)
    hosts = []
    for host, rec in sorted(state["hosts"].items()):
        if isinstance(rec, dict):
            status = ("ok" if rec.get("ok") else
                      "not_a_dispatcher" if rec.get("error") == "no_dispatcher" else
                      "error")
            hosts.append({"host": host, "ok": rec.get("ok"), "status": status,
                          "hostname": rec.get("hostname"), "ip": rec.get("ip"),
                          "last_attempt": rec.get("last_attempt"),
                          "last_ok": rec.get("last_ok"),
                          "error": rec.get("error") or ""})
    return {"schema": 1, "protocol": LAN_PEERS_PROTOCOL,
            "enabled": cfg["enabled"], "transport": "ssh-lan-only",
            "mode": "background",
            "self": {"id": node["id"], "name": node["name"],
                     "watcher": _lan_peer_watcher_alive()},
            "interval_seconds": cfg["interval"],
            "last_sync": state.get("updated"),
            "hosts": hosts, "peers": peers}


# --- background watcher (auto-started; never binds a port) ---

def _lan_peer_watcher_alive():
    data = load_json(LAN_PEERS_PID_PATH, None)
    if not isinstance(data, dict):
        return False
    try:
        pid = int(data.get("pid"))
    except (TypeError, ValueError):
        return False
    if pid <= 1 or pid == os.getpid():
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # Guard against PID reuse: the process must still be our peers watcher.
    try:
        proc = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "command="],
                              stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=2,
                              env=_lan_peer_ssh_env())
        command = proc.stdout.strip()
        if command and ("peers" not in command or "watch" not in command):
            return False
    except Exception:  # noqa: BLE001
        pass
    return True


def _lan_peer_script_signature():
    try:
        st = os.stat(os.path.abspath(__file__))
        return (st.st_ino, st.st_mtime_ns, st.st_size)
    except OSError:
        return None


def _lan_peer_ensure_watcher():
    """Start the detached peer-sync watcher once (best-effort, non-blocking).

    Only for the installed app home (~/.cowcat.ai/dispatcher): a repo checkout,
    a test copy, and an explicit MODEL_ROUTER_HOME never spawn background
    network work."""
    if (os.environ.get("MODEL_ROUTER_HOME") or "").strip():
        return False  # tests / explicit homes own themselves
    if os.path.abspath(HOME_DIR) == os.path.abspath(SKILL_DIR):
        return False  # checkout / test copy: never self-start background sync
    cfg = _lan_peers_config()
    if not cfg["enabled"] or not _lan_peer_ssh_available():
        return False
    if _lan_peer_watcher_alive():
        return True
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        try:
            if os.path.exists(LAN_PEERS_LOG_PATH) \
                    and os.path.getsize(LAN_PEERS_LOG_PATH) > 256 * 1024:
                os.replace(LAN_PEERS_LOG_PATH, LAN_PEERS_LOG_PATH + ".1")
        except OSError:
            pass
        log_fd = os.open(LAN_PEERS_LOG_PATH,
                         os.O_CREAT | os.O_WRONLY | os.O_APPEND, 0o600)
        try:
            os.fchmod(log_fd, 0o600)
        except OSError:
            pass
        log = os.fdopen(log_fd, "a", encoding="utf-8")
        try:
            subprocess.Popen(
                [sys.executable, "-B", os.path.abspath(__file__), "peers", "watch"],
                stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                start_new_session=True, env=_lan_peer_watcher_env())
        finally:
            log.close()
        return True
    except Exception:  # noqa: BLE001 - background sync must never break a command
        return False


def _lan_peer_watcher_env():
    allow = ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "LANG",
             "LC_ALL", "LC_CTYPE", "PYTHONIOENCODING", "SSH_AUTH_SOCK")
    env = {k: os.environ[k] for k in allow if k in os.environ}
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    env["MODEL_ROUTER_WORKSPACE"] = workspace_label()
    return env


# --- commands: peers ---

def cmd_peers_snapshot(args):
    snap = lan_peer_self_snapshot()
    print(json.dumps(snap, indent=2))
    return 0


def cmd_peers_ingest(args):
    raw = b""
    try:
        if not sys.stdin.isatty():
            raw = sys.stdin.buffer.read(LAN_PEERS_MAX_BYTES + 1)
    except Exception:  # noqa: BLE001
        raw = b""
    if len(raw) > LAN_PEERS_MAX_BYTES:
        fail(EXIT_POLICY, "peer_share",
             "snapshot exceeds %d bytes" % LAN_PEERS_MAX_BYTES)
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        fail(EXIT_FAIL, "peer_share", "snapshot is not valid JSON")
    clean = _lan_peer_sanitize_snapshot(payload)
    if not clean:
        fail(EXIT_POLICY, "peer_share", "unsupported or invalid peer snapshot")
    own_id = _lan_peer_self_node_id()
    if clean["node"]["id"] == own_id:
        out = {"schema": 1, "stored": False, "reason": "own_snapshot"}
    else:
        with state_lock():
            state = _lan_peers_state_load()
            _lan_peer_write_self(state)
            stored = _lan_peers_store_peer(state, clean, via="ssh-push")
            _lan_peers_prune(state)
            state["updated"] = now_iso()
            save_json(LAN_PEERS_PATH, state)
        out = {"schema": 1, "stored": bool(stored),
               "peer_id": clean["node"]["id"],
               "peer_name": clean["node"]["name"]}
    print(json.dumps(out))
    return 0


def cmd_peers_sync(args):
    hosts = [h.strip() for h in (getattr(args, "host", None) or []) if h.strip()]
    result = lan_peer_sync_once(force=True, hosts=hosts or None)
    if getattr(args, "json", False):
        print(json.dumps(result, indent=2))
        return 0
    print("LAN peers sync — %d peer(s) known" % result.get("peer_count", 0))
    for h in result.get("hosts") or []:
        line = "  %-24s %s" % (h.get("host"), "ok" if h.get("ok") else
                                "fail: %s" % (h.get("error") or "?"))
        if h.get("pulled"):
            line += " pulled"
        if h.get("pushed"):
            line += " pushed"
        print(line)
    return 0


def cmd_peers_status(args):
    summary = lan_peer_status_summary(full=bool(getattr(args, "full", False)))
    if getattr(args, "json", False):
        print(json.dumps(summary, indent=2))
        return 0
    print("LAN dispatcher nodes — transport: %s (%s)" %
          (summary["transport"], "enabled" if summary["enabled"] else "disabled"))
    print("  this node: %s (%s) — background sync %s" %
          (summary["self"]["name"], summary["self"]["id"],
           "running" if summary["self"]["watcher"] else "not running"))
    print("  last sync: %s" % (summary.get("last_sync") or "never"))
    if summary["peers"]:
        print("  peers:")
        for p in summary["peers"]:
            print("    %-24s via=%-16s models=%-3d reviews=%-3d seen=%s" %
                  (p["name"], p.get("via") or "?", p["models"], p["reviews"],
                   p.get("seen") or "?"))
    else:
        print("  peers: none shared yet")
    if summary["hosts"]:
        print("  hosts:")
        for h in summary["hosts"]:
            print("    %-24s %-4s %s%s" %
                  (h["host"], "ok" if h.get("ok") else "fail",
                   h.get("ip") or "",
                   (" — " + h["error"]) if h.get("error") else ""))
    return 0


def cmd_peers_watch(args):
    """Background peer-sync loop: SSH-only, no listening sockets."""
    stop = threading.Event()

    def _on_stop(signum, frame):
        stop.set()

    prev_term = signal.signal(signal.SIGTERM, _on_stop)
    prev_int = signal.signal(signal.SIGINT, _on_stop)
    lock_fd = None
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        lock_fd = os.open(LAN_PEERS_LOCK_PATH, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        if getattr(args, "once", False):
            result = lan_peer_sync_once(force=True)
            if getattr(args, "json", False):
                print(json.dumps(result, indent=2))
            return 0
        if not _lan_peers_config()["enabled"]:
            return 0
        signature = _lan_peer_script_signature()
        save_json(LAN_PEERS_PID_PATH, {"pid": os.getpid(), "started": now_iso(),
                                       "script": os.path.abspath(__file__)})
        while not stop.is_set():
            cfg = _lan_peers_config()
            if not cfg["enabled"]:
                break
            # A replaced bundle (upgrade) changes the script's identity: exit so
            # the new version's first command starts a matching watcher.
            if _lan_peer_script_signature() != signature:
                break
            try:
                lan_peer_sync_once(force=False)
            except Exception as exc:  # noqa: BLE001 - keep the loop alive
                try:
                    print("lan peers sync error: %s" % exc, file=sys.stderr, flush=True)
                except Exception:  # noqa: BLE001
                    pass
            schedule_compact_if_due(
                lambda msg: print(msg, file=sys.stderr, flush=True))
            deadline = time.time() + max(5.0, cfg["interval"])
            while not stop.is_set() and time.time() < deadline:
                stop.wait(min(1.0, max(0.05, deadline - time.time())))
        return 0
    finally:
        if lock_fd is not None:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)
        try:
            pid = load_json(LAN_PEERS_PID_PATH, {})
            if isinstance(pid, dict) and int(pid.get("pid") or 0) == os.getpid():
                os.remove(LAN_PEERS_PID_PATH)
        except Exception:  # noqa: BLE001
            pass
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)


def main():
    atexit.register(clear_link_clients)
    # Children (queue runner, interact) inherit this. Bytecode written into a
    # signed app bundle invalidates its code signature.
    os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
    p = argparse.ArgumentParser(
        description="model-router: unified model routing + shared quota ledger")
    sub = p.add_subparsers(dest="cmd", required=True)

    sp = sub.add_parser("list", help="show unified registry with quota headroom")
    sp.add_argument("--provider",
                    help="filter by family (gemini, lmstudio-cloud, lmstudio-local, "
                         "open-net, llamaswap) or provider class (local, "
                         "huggingface, openrouter, nvidia, groq, ...)")
    sp.add_argument("--tier", choices=["free", "paid", "gated"])
    sp.add_argument("--name")
    sp.add_argument("--all", action="store_true",
                    help="include paid, excluded-device, and offline models")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_list)

    sp = sub.add_parser("status", help="usage, blacklist, reservations, cross-workspace view")
    sp.add_argument("--workspace", help="label shown as 'this workspace'")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_status)

    sp = sub.add_parser("connector-status", help="connector availability snapshot")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_connector_status)

    sp = sub.add_parser("link", help="show LM Link clients and remote cloud LM hosts")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_link)

    sp = sub.add_parser("blacklist",
                        help="models excluded from dispatcher routing (manual chat still allowed)")
    sp.add_argument("--add", action="store_true")
    sp.add_argument("--remove", action="store_true")
    sp.add_argument("--model")
    sp.add_argument("--workspace")
    sp.add_argument("--reason")
    sp.set_defaults(func=cmd_blacklist)

    sp = sub.add_parser("note-running", help="record a model observed running")
    sp.add_argument("--model", required=True)
    sp.add_argument("--device")
    sp.add_argument("--state", default="running", choices=["running", "loaded", "idle"])
    sp.set_defaults(func=cmd_note_running)

    sp = sub.add_parser("call", help="Gemini generateContent with atomic quota guard")
    sp.add_argument("--model", required=True)
    sp.add_argument("--prompt")
    sp.add_argument("--prompt-file")
    sp.add_argument("--body-file", help="full Gemini request JSON (multi-turn)")
    sp.add_argument("--system")
    sp.add_argument("--max-output-tokens", type=int)
    sp.add_argument("--thinking-budget", type=int)
    sp.add_argument("--no-thinking", action="store_true",
                    help="skip the reasoning phase (same as --thinking-budget 0)")
    sp.add_argument("--wait", action="store_true",
                    help="wait for the rolling quota window instead of failing")
    sp.add_argument("--timeout", type=int, default=120)
    sp.add_argument("--retries", type=int, default=0,
                    help="retries for transient 429/5xx/pre-delivery failures")
    sp.add_argument("--max-backoff", type=float, default=30.0)
    sp.add_argument("--cache-ttl", type=int, default=0,
                    help="cache identical requests for N seconds (0=off)")
    sp.add_argument("--idempotency-key", help="return the first successful result for this key")
    sp.add_argument("--idempotency-ttl", type=int, default=86400)
    sp.add_argument("--approval-topic", help="required for gated/paid models")
    sp.add_argument("--allow-self-approval", action="store_true",
                    help="allow a poll recorded by this same workspace")
    sp.add_argument("--allow-corrupt-reset", action="store_true",
                    help="admit even if quota state was quarantined")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--mobile", action="store_true",
                    help="phone session: cap output tokens and ask for terse replies")
    sp.set_defaults(func=cmd_call)

    sp = sub.add_parser("http", help="narrow Gemini API proxy for managed research")
    sp.add_argument("--method", choices=["GET", "POST"], default="GET")
    sp.add_argument("--path", required=True)
    sp.add_argument("--body-file")
    sp.add_argument("--timeout", type=int, default=60)
    sp.set_defaults(func=cmd_http)

    sp = sub.add_parser("openai-call",
                       help="OpenAI-compatible call (LM Studio, llama-swap, open-network)")
    sp.add_argument("--model", required=True)
    sp.add_argument("--prompt")
    sp.add_argument("--prompt-file")
    sp.add_argument("--body-file")
    sp.add_argument("--max-output-tokens", type=int)
    sp.add_argument("--thinking-budget", type=int)
    sp.add_argument("--no-thinking", action="store_true",
                    help="skip the reasoning phase (same as --thinking-budget 0)")
    sp.add_argument("--timeout", type=int, default=None,
                    help="seconds (default: %d hosted, %d LAN/local)"
                         % (DEFAULT_TIMEOUT_HOSTED, DEFAULT_TIMEOUT_LAN))
    sp.add_argument("--approval-topic")
    sp.add_argument("--allow-self-approval", action="store_true")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--mobile", action="store_true",
                    help="phone session: cap output tokens and ask for terse replies")
    sp.set_defaults(func=cmd_openai_call)

    sp = sub.add_parser("embed", help="create embeddings via an open-net embedding model")
    sp.add_argument("--input", help="text to embed")
    sp.add_argument("--input-file",
                    help="file with text: a JSON string array or newline-separated lines")
    sp.add_argument("--model", help="embedding model id (default: auto-select by metadata)")
    sp.add_argument("--timeout", type=int, default=120)
    sp.add_argument("--approval-topic")
    sp.add_argument("--allow-self-approval", action="store_true")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--workspace")
    sp.set_defaults(func=cmd_embed)

    sp = sub.add_parser("stream", help="stream Gemini SSE with quota/gate/ledger")
    sp.add_argument("--model", required=True)
    sp.add_argument("--prompt")
    sp.add_argument("--prompt-file")
    sp.add_argument("--body-file", help="full Gemini request JSON (multi-turn)")
    sp.add_argument("--system")
    sp.add_argument("--max-output-tokens", type=int)
    sp.add_argument("--thinking-budget", type=int)
    sp.add_argument("--timeout", type=int, default=120)
    sp.add_argument("--wait", action="store_true",
                    help="wait for the rolling quota window instead of failing")
    sp.add_argument("--retries", type=int, default=2,
                    help="retries for transient provider 429/5xx on stream open")
    sp.add_argument("--max-backoff", type=float, default=30.0)
    sp.add_argument("--approval-topic")
    sp.add_argument("--allow-self-approval", action="store_true")
    sp.add_argument("--allow-corrupt-reset", action="store_true")
    sp.add_argument("--workspace")
    sp.add_argument("--mobile", action="store_true",
                    help="phone session: cap output tokens and ask for terse replies")
    sp.set_defaults(func=cmd_stream)

    sp = sub.add_parser("log", help="record LM Studio (session-based) calls")
    sp.add_argument("--model")
    sp.add_argument("--family")
    sp.add_argument("--session",
                    help="LmStudio <project>/<session>; estimates token usage from the session store")
    sp.add_argument("--tokens-in", type=int, default=0)
    sp.add_argument("--tokens-out", type=int, default=0)
    sp.add_argument("--requests", type=int, default=1)
    sp.add_argument("--duration-s", type=float)
    sp.add_argument("--tokens-only", action="store_true",
                    help="tokens only: the request was already counted by authorize")
    sp.add_argument("--class", dest="klass",
                    help="model class for per-tier accounting (local, lan, "
                         "gemini, huggingface, openrouter, ...; legacy "
                         "this-mac accepted)")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_log)

    sp = sub.add_parser("authorize",
                        help="grant one session-managed turn under strict bounds")
    sp.add_argument("--family", default="lmstudio-local")
    sp.add_argument("--model")
    sp.add_argument("--tokens", type=int, default=0,
                    help="estimated input tokens for the turn")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_authorize)

    sp = sub.add_parser("bounds", help="strict bounds status (caps and headroom)")
    sp.add_argument("--daily-token-cap", action="append", default=[],
                    metavar="CLASS=ON|OFF",
                    help="switch the daily token cap for one model class "
                         "(or all=on|off); repeatable")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_bounds)

    sp = sub.add_parser("cost", help="spend report from the ledger")
    sp.add_argument("--days", type=int, default=7)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_cost)

    sp = sub.add_parser("optimize", help="quota/latency/cache/reservation analysis")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_optimize)

    sp = sub.add_parser("dispatch", help="recommend best model (primary + fallbacks)")
    sp.add_argument("--task", required=True)
    sp.add_argument("--complexity", default="medium", choices=["low", "medium", "high"])
    sp.add_argument("--priority", default="normal", choices=["normal", "high"])
    sp.add_argument("--latency-sensitive", action="store_true")
    sp.add_argument("--policy", default="balanced",
                    choices=["balanced", "fastest", "cheapest", "best_quality",
                             "private", "high_stakes"])
    sp.add_argument("--needs", help="comma list: vision,tools,json,long-context")
    sp.add_argument("--privacy", choices=list(_PRIVACY_DOMAINS),
                    help="data-locality domain; default wan-allowed (private_only forces this-device)")
    sp.add_argument("--private-only", action="store_true")
    sp.add_argument("--risk", default="normal", choices=["low", "normal", "high"])
    sp.add_argument("--exclude",
                    help="comma-separated model ids never to select "
                         "(autoswitch: models already tried for this job)")
    sp.add_argument("--callable-only", action="store_true",
                    help="only include models router.py call can execute")
    sp.add_argument("--allow-lite-high", action="store_true",
                    help="override the high-complexity capability floor")
    sp.add_argument("--allow-duplicate", action="store_true",
                    help="override duplicate-work block (exit 3 without it)")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--mobile", action="store_true",
                    help="phone session: route for speed (forces latency-sensitive)")
    sp.set_defaults(func=cmd_dispatch)

    sp = sub.add_parser("announce", help="task lifecycle (start/finish/fail/heartbeat/note)")
    sp.add_argument("--event", required=True,
                    choices=["start", "finish", "fail", "heartbeat", "note"])
    sp.add_argument("--task")
    sp.add_argument("--model")
    sp.add_argument("--note")
    sp.add_argument("--id", dest="task_id")
    sp.add_argument("--force", action="store_true",
                    help="allow closing a task owned by another workspace")
    sp.add_argument("--workspace")
    sp.add_argument("--private", action="store_true",
                    help="store no task text in shared views (fingerprint only)")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_announce)

    sp = sub.add_parser("decision", help="record a paid-model approval poll")
    sp.add_argument("--topic", required=True)
    sp.add_argument("--approves", type=int, default=0)
    sp.add_argument("--denies", type=int, default=0)
    sp.add_argument("--used", action="store_true")
    sp.add_argument("--note")
    sp.add_argument("--workspace")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_decision)

    sp = sub.add_parser("feedback", help="record quality outcome for a model/task")
    sp.add_argument("--task-id")
    sp.add_argument("--model")
    sp.add_argument("--success", choices=["true", "false", "1", "0", "yes", "no"])
    sp.add_argument("--quality", type=int, help="1..5")
    sp.add_argument("--task-class", choices=["chat", "code", "vision",
                                             "extraction", "summarization",
                                             "research"])
    sp.add_argument("--note")
    sp.add_argument("--workspace")
    sp.set_defaults(func=cmd_feedback)

    sp = sub.add_parser("quality", help="aggregate feedback scores per model")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_quality)

    sp = sub.add_parser("compact", help="expire/archive stale state (try --dry-run)")
    sp.add_argument("--dry-run", action="store_true")
    sp.add_argument("--task-days", type=int, default=30)
    sp.add_argument("--keep-days", type=int, default=7)
    sp.set_defaults(func=cmd_compact)

    sp = sub.add_parser("capabilities", help="dispatcher capability manifest")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--prompt", action="store_true")
    sp.add_argument("--model", help="selected model for prompt context")
    sp.set_defaults(func=cmd_capabilities)

    sp = sub.add_parser("sync-local",
                        help="sync local + LM Link models from lms into the inventory overlay")
    sp.add_argument("--force", action="store_true",
                    help="ignore the 30 s throttle")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_sync_local)

    sp = sub.add_parser("llamaswap", help="control llama-swap servers (provider family)")
    sp.set_defaults(func=lambda a: fail(EXIT_FAIL, "usage", "llamaswap needs a subcommand"))
    lss = sp.add_subparsers(dest="llsub", required=True)
    lss.add_parser("status", help="show llama-swap models + load status")
    lss.choices["status"].add_argument("--server")
    lss.choices["status"].add_argument("--json", action="store_true")
    lss.choices["status"].set_defaults(func=cmd_llamaswap_status)
    lss.add_parser("load", help="force-load a llama-swap model (manual override)")
    lss.choices["load"].add_argument("model", metavar="MODEL",
                                      help="api_model or llamaswap:<server>:<model>")
    lss.choices["load"].add_argument("--server")
    lss.choices["load"].set_defaults(func=cmd_llamaswap_load)
    lss.add_parser("sync", help="refresh llama-swap inventory")
    lss.choices["sync"].add_argument("--force", action="store_true")
    lss.choices["sync"].add_argument("--json", action="store_true")
    lss.choices["sync"].set_defaults(func=cmd_llamaswap_sync)
    lss.add_parser("list", help="list llama-swap models")
    lss.choices["list"].add_argument("--json", action="store_true")
    lss.choices["list"].set_defaults(func=cmd_llamaswap_list)

    sp = sub.add_parser("refresh", help="re-fetch live Gemini model list")
    sp.add_argument("--probe", action="store_true",
                    help="probe each eligible model with one minimal live call")
    sp.add_argument("--probe-cloud", action="store_true",
                    help="probe each lmstudio-cloud model with a 1-token call (needs the local server)")
    sp.add_argument("--probe-budget", type=float, default=120.0, metavar="SECONDS",
                    help="wall-clock cap for the whole --probe phase (default 120; 0 = unbounded)")
    sp.add_argument("--probe-timeout", type=float, default=20.0, metavar="SECONDS",
                    help="per-attempt HTTP timeout while probing (default 20)")
    sp.add_argument("--update-registry", action="store_true",
                    help="merge the live catalog into registry.json")
    sp.add_argument("--assist-model", default=None, metavar="MODEL",
                    help="classify newly added models with this model ('auto' preferred)")
    sp.add_argument("--dry-run", action="store_true",
                    help="with --update-registry: report changes without writing")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_refresh)

    sp = sub.add_parser("paid",
                        help="shared paid-model toggle (default: off)")
    sp.add_argument("action", nargs="?", default="status",
                    choices=["status", "enable", "disable"])
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_paid)

    sp = sub.add_parser("key", help="store/clear/inspect API keys")
    sp.add_argument("action", nargs="?", default="status",
                    choices=["status", "set", "clear", "list"])
    sp.add_argument("--provider", default="gemini",
                    help="provider id for set/clear/status (default: gemini; "
                         "see `key list`)")
    sp.add_argument("--reveal", action="store_true",
                    help="include key values in `key list` output (omitted by default)")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_key)

    sp = sub.add_parser("probe-open-net",
                        help="probe OpenAI-compatible public endpoints (free /models GET)")
    sp.add_argument("--update-registry", action="store_true",
                    help="add reachable endpoints' chat models to the open-net provider")
    sp.add_argument("--if-stale", type=float, metavar="SECONDS",
                    help="skip the probe when the saved probe is newer than SECONDS")
    sp.add_argument("--timeout", type=int, default=4)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_probe_open_net)

    sp = sub.add_parser("probe-copilot",
                        help="refresh the GitHub Copilot model catalog (free /models GET)")
    sp.add_argument("--if-stale", type=float, metavar="SECONDS",
                    help="skip the probe when the cached catalog is newer than SECONDS")
    sp.add_argument("--timeout", type=int, default=8)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_probe_copilot)

    sp = sub.add_parser("scan-keys",
                        help="API-key availability snapshot for scan (no secrets)")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_scan_keys)

    sp = sub.add_parser("probe-endpoint",
                        help="probe an OpenAI-compatible endpoint with its configured key")
    sp.add_argument("--url", required=True)
    sp.add_argument("--timeout", type=float, default=4)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_probe_endpoint)

    sp = sub.add_parser("endpoint-key",
                        help="resolve the configured bearer key for an endpoint")
    sp.add_argument("--url", required=True)
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_endpoint_key)

    sp = sub.add_parser("interact", help="dispatch and enqueue an async external-model interaction")
    sp.add_argument("--task", required=True)
    sp.add_argument("--model", help="optional explicit model; otherwise dispatcher chooses")
    sp.add_argument("--prompt")
    sp.add_argument("--prompt-stdin", action="store_true",
                    help="read the prompt from stdin instead of argv")
    sp.add_argument("--prompt-file")
    sp.add_argument("--body-file")
    sp.add_argument("--max-output-tokens", type=int)
    sp.add_argument("--thinking-budget", type=int,
                    help="thinking budget: 0 disables; code tasks default to 0")
    sp.add_argument("--no-thinking", action="store_true",
                    help="disable thinking (same as --thinking-budget 0)")
    sp.add_argument("--complexity", default="medium", choices=["low", "medium", "high"])
    sp.add_argument("--priority", default="normal", choices=["normal", "high"])
    sp.add_argument("--policy", default="balanced",
                    choices=["balanced", "fastest", "cheapest", "best_quality",
                             "private", "high_stakes"])
    sp.add_argument("--needs")
    sp.add_argument("--schedule",
                    help="run_now|run_later|at:<ISO> (default run_now)")
    sp.add_argument("--privacy", choices=list(_PRIVACY_DOMAINS),
                    help="data-locality domain; default wan-allowed (private_only forces this-device)")
    sp.add_argument("--private-only", action="store_true")
    sp.add_argument("--risk", default="normal", choices=["low", "normal", "high"])
    sp.add_argument("--max-attempts", type=int, default=3)
    sp.add_argument("--timeout", type=int, default=None,
                    help="seconds per attempt, max %d (default: %d hosted, %d LAN/local or COWCAT_AI_LAN_TIMEOUT)"
                         % (MAX_TIMEOUT_SECONDS, DEFAULT_TIMEOUT_HOSTED, DEFAULT_TIMEOUT_LAN))
    sp.add_argument("--retry-backoff", type=float, default=10)
    sp.add_argument("--idempotency-key")
    sp.add_argument("--workspace")
    sp.add_argument("--no-start", action="store_true")
    sp.add_argument("--attach-runner", dest="attach_runner", action="store_true",
                    help="keep the queue runner in this session (needed for LAN "
                         "models on macOS; it exits when the session ends)")
    # Output is always JSON; the flag exists so every command accepts it and
    # clients (RouterClient) need no per-command special case.
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--mobile", action="store_true",
                    help="phone session: fast routing, capped output, terse replies")
    sp.add_argument("--controller",
                    help="stable conversation identity; defaults to workspace label")
    sp.add_argument("--delivery", choices=list(_DELIVERY_MODES), default=None,
                    help="how results reach the controller; unavailable modes fall back to notify")
    sp.set_defaults(func=cmd_interact)

    q = sub.add_parser("queue", help="durable concurrent request queue")
    qs = q.add_subparsers(dest="queue_cmd", required=True)

    qp = qs.add_parser("submit", help="enqueue a model call")
    qp.add_argument("--model", required=True)
    qp.add_argument("--prompt")
    qp.add_argument("--prompt-file")
    qp.add_argument("--body-file")
    qp.add_argument("--max-output-tokens", type=int)
    qp.add_argument("--thinking-budget", type=int,
                    help="thinking budget: 0 disables; code tasks default to 0")
    qp.add_argument("--no-thinking", action="store_true",
                    help="disable thinking (same as --thinking-budget 0)")
    qp.add_argument("--approval-topic")
    qp.add_argument("--priority", choices=["normal", "high"], default="normal")
    qp.add_argument("--workspace")
    qp.add_argument("--max-attempts", type=int, default=3)
    qp.add_argument("--timeout", type=int, default=None,
                    help="seconds per attempt, max %d (default: %d hosted, %d LAN/local or COWCAT_AI_LAN_TIMEOUT)"
                         % (MAX_TIMEOUT_SECONDS, DEFAULT_TIMEOUT_HOSTED, DEFAULT_TIMEOUT_LAN))
    qp.add_argument("--retry-backoff", type=float, default=10)
    qp.add_argument("--idempotency-key")
    qp.add_argument("--schedule",
                    help="run_now|run_later|at:<ISO> (default run_now); at:/--run-after hold the job")
    qp.add_argument("--run-after",
                    help="queue no earlier than this ISO time; hold until then")
    qp.add_argument("--fallback-models",
                    help="comma-separated models tried on retry")
    qp.add_argument("--dispatch-task", dest="dispatch_task",
                    help="task descriptor kept for autoswitch re-ranking")
    qp.add_argument("--complexity", default="medium",
                    choices=["low", "medium", "high"])
    qp.add_argument("--policy", default="balanced",
                    choices=["balanced", "fastest", "cheapest", "best_quality",
                             "private", "high_stakes"])
    qp.add_argument("--needs", help="comma list: vision,tools,json,long-context")
    qp.add_argument("--risk", default="normal",
                    choices=["low", "normal", "high"])
    qp.add_argument("--privacy", choices=list(_PRIVACY_DOMAINS),
                    help="data-locality domain kept for autoswitch")
    qp.add_argument("--private-only", action="store_true")
    qp.add_argument("--no-autoswitch", dest="no_autoswitch", action="store_true",
                    help="retry the same model instead of switching on failure")
    qp.add_argument("--workers", type=int, default=4)
    qp.add_argument("--dispatch-why", dest="dispatch_why",
                    help="why this model was chosen (shown in the response)")
    qp.add_argument("--no-start", action="store_true")
    qp.add_argument("--attach-runner", dest="attach_runner", action="store_true",
                    help="keep the queue runner in this session (needed for LAN "
                         "models on macOS; it exits when the session ends)")
    qp.add_argument("--controller",
                    help="stable conversation identity; defaults to workspace label")
    qp.add_argument("--delivery", choices=list(_DELIVERY_MODES), default=None,
                    help="how results reach the controller; unavailable modes fall back to notify")
    qp.add_argument("--json", action="store_true")
    qp.add_argument("--mobile", action="store_true",
                    help="phone session: cap hosted-provider output at runtime; LAN models stay uncapped")
    qp.set_defaults(func=cmd_queue_submit)

    qp = qs.add_parser("batch",
                       help="enqueue one job per payload file per model")
    qp.add_argument("--payload-dir", required=True)
    qp.add_argument("--pattern", default="*",
                    help="glob inside payload-dir (default: every file)")
    qp.add_argument("--model", action="append", required=True,
                    help="model id; repeat for each model that should review every payload")
    qp.add_argument("--max-output-tokens", type=int)
    qp.add_argument("--thinking-budget", type=int,
                    help="thinking budget for every job (0 disables; code payloads default to 0)")
    qp.add_argument("--no-thinking", action="store_true",
                    help="disable thinking for every job (same as --thinking-budget 0)")
    qp.add_argument("--priority", choices=["normal", "high"], default="normal")
    qp.add_argument("--max-attempts", type=int, default=3)
    qp.add_argument("--timeout", type=int, default=None,
                    help="seconds per attempt, max %d (default: %d hosted, %d LAN/local or COWCAT_AI_LAN_TIMEOUT)"
                         % (MAX_TIMEOUT_SECONDS, DEFAULT_TIMEOUT_HOSTED, DEFAULT_TIMEOUT_LAN))
    qp.add_argument("--retry-backoff", type=float, default=10)
    qp.add_argument("--privacy", choices=list(_PRIVACY_DOMAINS))
    qp.add_argument("--private-only", action="store_true")
    qp.add_argument("--no-autoswitch", dest="no_autoswitch", action="store_true")
    qp.add_argument("--approval-topic")
    qp.add_argument("--dispatch-task-prefix", dest="dispatch_task_prefix",
                    default="", help="prefix for each job's task descriptor")
    qp.add_argument("--workspace")
    qp.add_argument("--workers", type=int, default=4)
    qp.add_argument("--no-start", action="store_true")
    qp.add_argument("--attach-runner", dest="attach_runner", action="store_true",
                    help="keep the queue runner in this session (needed for LAN "
                         "models on macOS; it exits when the session ends)")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_batch)

    qp = qs.add_parser("claim",
                       help="atomically claim a ready handoff for delivery")
    qp.add_argument("--id", required=True)
    qp.add_argument("--controller")
    qp.add_argument("--lease", type=int, default=120)
    # Output is always JSON; the flag exists so every command accepts it.
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_claim)

    qp = qs.add_parser("ack",
                       help="acknowledge a claimed handoff as delivered")
    qp.add_argument("--id", required=True)
    qp.add_argument("--token", required=True)
    qp.add_argument("--via", choices=list(_DELIVERY_MODES))
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_ack)

    qp = qs.add_parser("list", help="list tracked queue jobs")
    qp.add_argument("--limit", type=int, default=50)
    qp.add_argument("--force", action="store_true",
                    help="operator override: include every workspace")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_list)

    qp = qs.add_parser("get", help="get a queue job and its result")
    qp.add_argument("--id", required=True)
    qp.add_argument("--force", action="store_true",
                    help="operator override: read across workspaces")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_get)

    qp = qs.add_parser("cancel", help="cancel a queued/running job (own workspace only)")
    qp.add_argument("--id", required=True)
    qp.add_argument("--force", action="store_true",
                    help="operator override: act across workspaces")
    qp.set_defaults(func=cmd_queue_cancel)

    qp = qs.add_parser("wait", help="wait for a job result")
    qp.add_argument("--id", required=True)
    qp.add_argument("--timeout", type=float, default=300)
    qp.add_argument("--force", action="store_true",
                    help="operator override: read across workspaces")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_wait)

    qp = qs.add_parser("status", help="queue counts and recent jobs")
    qp.add_argument("--force", action="store_true",
                    help="operator override: include every workspace")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_status)

    qp = qs.add_parser("retry", help="requeue a failed/cancelled job (own workspace only)")
    qp.add_argument("--id", required=True)
    qp.add_argument("--force", action="store_true",
                    help="operator override: act across workspaces")

    qp.add_argument("--workers", type=int, default=4)
    qp.add_argument("--no-start", action="store_true")
    qp.add_argument("--attach-runner", dest="attach_runner", action="store_true",
                    help="keep the queue runner in this session (needed for LAN "
                         "models on macOS; it exits when the session ends)")
    qp.set_defaults(func=cmd_queue_retry)

    qp = qs.add_parser("purge", help="remove old terminal jobs (own workspace only)")
    qp.add_argument("--days", type=int, default=7)
    qp.add_argument("--force", action="store_true",
                    help="operator override: act across workspaces")

    qp.set_defaults(func=cmd_queue_purge)

    qp = qs.add_parser("updates", help="read incremental job events")
    qp.add_argument("--id", required=True)
    qp.add_argument("--since", type=int, default=0)
    qp.add_argument("--wait", type=float, default=0)
    qp.add_argument("--force", action="store_true",
                    help="operator override: read across workspaces")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_updates)

    qp = qs.add_parser("watch", help="stream job events until terminal")
    qp.add_argument("--id", required=True)
    qp.add_argument("--since", type=int, default=0)
    qp.add_argument("--force", action="store_true",
                    help="operator override: read across workspaces")
    qp.set_defaults(func=cmd_queue_watch)

    qp = qs.add_parser("inbox", help="read completion notifications")
    qp.add_argument("--workspace")
    qp.add_argument("--controller",
                    help="only rows this controller may claim (plus legacy rows)")
    qp.add_argument("--mark-read", action="store_true")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_inbox)

    qp = qs.add_parser("handoffs",
                       help="non-delivered handoffs owned by a controller")
    qp.add_argument("--controller", required=True)
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_handoffs)

    qp = qs.add_parser("ensure-runner",
                       help="start the queue runner unless one is alive")
    qp.add_argument("--workers", type=int, default=4)
    qp.add_argument("--attach-runner", dest="attach_runner",
                    action="store_true")
    qp.add_argument("--json", action="store_true")
    qp.set_defaults(func=cmd_queue_ensure_runner)

    qp = qs.add_parser("run", help="run the multithreaded queue worker")
    qp.add_argument("--workers", type=int, default=4)
    qp.add_argument("--idle-timeout", type=float, default=120)
    qp.set_defaults(func=cmd_queue_run)

    sp = sub.add_parser("auto-review",
                        help="silent post-job quality review (internal)")
    sp.add_argument("--id", required=True)
    sp.set_defaults(func=cmd_auto_review)

    sp = sub.add_parser(
        "record-interaction",
        help="record one compact chat interaction for background review (internal)")
    sp.add_argument("--data", help="JSON record (default: read stdin)")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_record_interaction)

    sp = sub.add_parser(
        "interaction-review",
        help="silent background review of interactions into learned instructions (internal)")
    sp.add_argument("--if-due", dest="if_due", action="store_true")
    sp.add_argument("--force", action="store_true")
    sp.add_argument("--json", action="store_true")
    sp.set_defaults(func=cmd_interaction_review)

    sp = sub.add_parser(
        "peers",
        help="LAN dispatcher nodes: share models, statistics and reviews (SSH-only, LAN-only, background)")
    sp.set_defaults(func=lambda a: fail(EXIT_FAIL, "usage", "peers needs a subcommand"))
    prs = sp.add_subparsers(dest="peers_cmd", required=True)

    pp = prs.add_parser("snapshot", help="print this node's shared snapshot as JSON")
    pp.add_argument("--json", action="store_true")
    pp.set_defaults(func=cmd_peers_snapshot)

    pp = prs.add_parser("ingest", help="merge a peer snapshot from stdin (SSH-only)")
    pp.add_argument("--json", action="store_true")
    pp.set_defaults(func=cmd_peers_ingest)

    pp = prs.add_parser("sync", help="pull/push snapshots with LAN peers now")
    pp.add_argument("--host", action="append",
                    help="SSH alias/host to sync with (repeatable; default: config + auto-discovery)")
    pp.add_argument("--json", action="store_true")
    pp.set_defaults(func=cmd_peers_sync)

    pp = prs.add_parser("status", help="show known LAN dispatcher nodes")
    pp.add_argument("--full", action="store_true")
    pp.add_argument("--json", action="store_true")
    pp.set_defaults(func=cmd_peers_status)

    pp = prs.add_parser("watch", help="background LAN peer sync loop (auto-started)")
    pp.add_argument("--once", action="store_true")
    pp.add_argument("--json", action="store_true")
    pp.set_defaults(func=cmd_peers_watch)

    args = p.parse_args()
    _LINK_COMMANDS = {"list", "status", "link", "dispatch", "interact",
                      "openai-call", "queue", "sync-local", "capabilities"}
    if args.cmd in _LINK_COMMANDS:
        try:
            link_clients()
        except Exception:  # noqa: BLE001 - startup elucidation is best-effort
            pass
    if args.cmd != "peers":
        try:
            # Background LAN peer sharing: detached, SSH-only, LAN-only. Never
            # blocks the command and never starts in tests (MODEL_ROUTER_HOME).
            _lan_peer_ensure_watcher()
        except Exception:  # noqa: BLE001 - background sync is best-effort
            pass
    code = args.func(args)
    for warning in WARNINGS:
        print(warning, file=sys.stderr)
    sys.exit(code)


if __name__ == "__main__":
    main()
