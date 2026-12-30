#!/usr/bin/env python3
"""Capture cowcat.ai's six documentation screenshots from an isolated demo.

The app runs from this checkout with a temporary Project Atlas workspace,
private skill/memory stores, a fake lms CLI, a fake dispatcher, and a loopback
model catalog. Real defaults are exported and restored. Images are published
only after every requested window has been captured and dimension-checked.
"""

import argparse
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import ui_automation_tests as ui  # noqa: E402

CAPTURE_SPECS = {
    "main.png": ("main", 1280, 840),
    # The native Settings scene is fixed-size; capture its actual bounds.
    "settings.png": (ui.SETTINGS_WINDOW_ID, None, None),
    "modelserver.png": ("tool.modelServer", 1040, 780),
    "router.png": ("tool.router", 1120, 820),
    "research.png": ("tool.research", 1200, 840),
    "skills.png": ("tool.skills", 1100, 720),
}


def write_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n",
                    encoding="utf-8")


def png_dimensions(path):
    with open(path, "rb") as handle:
        header = handle.read(24)
    if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" \
            or header[12:16] != b"IHDR":
        raise ValueError("not a PNG capture")
    return struct.unpack(">II", header[16:24])


def validate_capture(path, window_width, window_height):
    """Require one consistent 1x/2x/3x scale on both image axes."""
    if window_width <= 0 or window_height <= 0:
        raise ValueError("window dimensions must be positive")
    pixel_width, pixel_height = png_dimensions(path)
    scale_x = pixel_width / window_width
    scale_y = pixel_height / window_height
    scale = round(scale_x)
    if (scale not in (1, 2, 3) or abs(scale_x - scale_y) > 0.02
            or abs(scale_x - scale) > 0.02):
        raise ValueError(
            "capture scale mismatch: image is %dx%d, window is %dx%d "
            "(axis scales %.3f and %.3f)" % (
                pixel_width, pixel_height, window_width, window_height,
                scale_x, scale_y))
    return pixel_width, pixel_height, scale


def seed_demo_workspace(workspace, base_url="http://127.0.0.1:1234/v1"):
    """Create friendly, entirely fictional chat and research content."""
    workspace = Path(workspace)
    workspace.mkdir(parents=True, exist_ok=True)
    (workspace / "README.md").write_text(
        "# Project Atlas\n\n"
        "Project Atlas is a fictional community science notebook. The launch "
        "is planned for next Friday, with a small beta group and a friendly "
        "support rotation.\n\n"
        "## Launch sequence\n"
        "- Wednesday: finish onboarding and accessibility checks.\n"
        "- Thursday: rehearse the demo and confirm support coverage.\n"
        "- Friday: publish the release notes and welcome the beta group.\n",
        encoding="utf-8")
    (workspace / "launch-notes.md").write_text(
        "# Launch notes\n\n"
        "Keep the announcement short and welcoming. Maya owns support on "
        "launch morning; Leo owns the release checklist. The open decision is "
        "whether the welcome tour should be two or three steps.\n",
        encoding="utf-8")

    now = time.time() - 978307200  # Cocoa reference date: 2001-01-01
    messages = [
        {
            "role": "user",
            "text": "We’re launching Project Atlas next Friday. Can you turn "
                    "our notes into a concise launch plan?",
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0,
        },
        {
            "role": "assistant",
            "text": "## Project Atlas launch plan\n\n"
                    "Goal: welcome the beta group with a reliable, friendly launch.\n\n"
                    "1. Wednesday — polish. Finish the onboarding and accessibility checks.\n"
                    "2. Thursday — rehearse. Run the demo, verify the release checklist, and confirm support coverage.\n"
                    "3. Friday — launch. Publish the release notes and welcome new members.\n\n"
                    "I’ll keep the welcome-tour choice visible as the only open decision.",
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0, "createdAt": now - 18,
            "workDuration": 1.8,
        },
        {
            "role": "tool", "toolName": "read_file", "toolCallId": "atlas-read-1",
            "text": "Read README.md and launch-notes.md\n"
                    "Found the launch sequence, owners, and one open decision.",
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0,
        },
        {
            "role": "user",
            "text": "Please draft a short team update too.",
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0,
        },
        {
            "role": "assistant",
            "text": "## Team update\n\n"
                    "We’re on track for Friday. Wednesday is for final checks, "
                    "Thursday is our rehearsal, and Friday we’ll welcome the beta group. "
                    "Maya covers support on launch morning; Leo owns the checklist. "
                    "Let’s settle the welcome-tour length at Thursday’s rehearsal.",
            "cancelled": False, "hidden": False, "isError": False,
            "isNotice": False, "order": 0, "createdAt": now - 4,
            "workDuration": 1.2,
        },
    ]
    session = {
        "id": "atlas-launch", "title": "Project Atlas launch plan",
        "model": "lmstudio:atlas-chat", "reasoning": "medium",
        "titleGenerated": True, "updated": now, "messages": messages,
    }
    state = workspace / ".cowcat.ai" / "workspaces" / "local"
    write_json(state / "sessions" / "atlas-launch.json", session)
    write_json(state / "index.json", [{
        "id": "atlas-launch", "title": "Project Atlas launch plan",
        "updated": now, "workspace": "local", "model": "lmstudio:atlas-chat",
        "titleGenerated": True,
    }])

    report = (
        "## Launch readiness\n\n"
        "Project Atlas is ready for a small beta launch next Friday. The "
        "onboarding, accessibility, and support checks have clear owners and "
        "a simple sequence. [S1]\n\n"
        "### Before launch\n"
        "- Wednesday: finish onboarding and accessibility checks. [S1]\n"
        "- Thursday: rehearse the demo and choose a two- or three-step welcome tour. [S2]\n"
        "- Friday: publish the release notes; Maya covers support and Leo owns the checklist. [S2]\n\n"
        "### Open decision\n"
        "Choose the welcome-tour length during Thursday’s rehearsal. [S2]"
    )
    candidates = [
        {
            "id": "lmstudio:atlas-chat", "label": "Atlas Chat",
            "provider": "lmstudio", "modelName": "atlas-chat",
            "baseURL": base_url, "source": "local", "isPaid": False,
            "contextLength": 32768, "toolUse": True, "vision": False,
        },
        {
            "id": "lmstudio:atlas-reasoning", "label": "Atlas Reasoning",
            "provider": "lmstudio", "modelName": "atlas-reasoning",
            "baseURL": base_url, "source": "local", "isPaid": False,
            "contextLength": 65536, "toolUse": True, "vision": False,
        },
    ]
    task = {
        "id": "atlas-research",
        "question": "What should we know before the Project Atlas launch?",
        "createdAt": now - 180, "updatedAt": now, "phase": "completed",
        "depth": "standard", "scopes": ["workspace"],
        "modelID": "lmstudio:atlas-chat", "baseURL": base_url,
        "engine": "native", "reasoning": "high", "workerCount": 2,
        "paidTokenLimit": None, "approvalTopic": None, "routerTaskID": None,
        "priority": "normal", "privateOnly": True,
        "modelCatalog": candidates,
        "leadModelID": "lmstudio:atlas-chat",
        "workerModelID": "lmstudio:atlas-reasoning",
        "verifierModelID": "lmstudio:atlas-chat",
        "plan": {
            "subquestions": [
                {"id": "atlas-q1", "question": "What is the launch sequence?",
                 "queries": ["Project Atlas launch sequence"]},
                {"id": "atlas-q2", "question": "Who owns launch support?",
                 "queries": ["Project Atlas support owners"]},
            ],
            "successCriteria": ["Cite every launch finding", "Name open decisions"],
        },
        "workers": [
            {"id": "atlas-worker-1", "title": "Launch sequence",
             "question": "What is the launch sequence?",
             "queries": ["Project Atlas launch sequence"], "sourceIDs": ["S1"],
             "state": "completed",
             "findings": "Wednesday checks, Thursday rehearsal, Friday launch. [S1]",
             "error": None},
            {"id": "atlas-worker-2", "title": "Owners and open decisions",
             "question": "Who owns launch support?",
             "queries": ["Project Atlas support owners"], "sourceIDs": ["S2"],
             "state": "completed",
             "findings": "Maya owns support; Leo owns the checklist. [S2]",
             "error": None},
        ],
        "sources": [
            {"id": "S1", "kind": "workspace", "title": "Project Atlas overview",
             "location": "README.md",
             "excerpt": "Launch sequence and beta-group goals.",
             "retrievedAt": now - 120, "contentHash": "a" * 64, "trustTier": 0},
            {"id": "S2", "kind": "workspace", "title": "Launch notes",
             "location": "launch-notes.md",
             "excerpt": "Support owners and the welcome-tour decision.",
             "retrievedAt": now - 110, "contentHash": "b" * 64, "trustTier": 0},
        ],
        "events": [
            {"id": "atlas-event-1", "timestamp": now, "phase": "completed",
             "message": "Report ready — 2 workspace sources checked and cited."},
        ],
        "verification": "Verified: both workspace sources agree on the launch sequence.",
        "citationAudit": "Citation audit: 2 source IDs cited; no invalid IDs or uncited findings.",
        "report": report, "followUps": [], "error": None,
        "budget": {"maxWorkers": 4, "maxSources": 24, "maxQueries": 16,
                   "maxDurationSeconds": 900, "maxTokens": 200000},
        "metrics": {"estimatedInputTokens": 2840, "estimatedOutputTokens": 920,
                    "paidInputTokens": None, "paidOutputTokens": None,
                    "paidReservedTokens": 0, "searchQueries": 2, "sourceCount": 2,
                    "startedAt": now - 180, "finishedAt": now},
    }
    research = workspace / ".cowcat.ai" / "research" / "atlas-research"
    write_json(research / "task.json", task)
    (research / "report.md").write_text(report + "\n", encoding="utf-8")


def seed_demo_skills(storage):
    """Seed the only skill root the current app reads; block legacy import."""
    skills = Path(storage) / "skills"
    skills.mkdir(parents=True, exist_ok=True)
    write_json(skills / ".skill-import.json", {
        "schema": 1, "at": "2026-12-30T12:00:00Z",
        "sources": [], "imported": 0,
    })
    content = {
        "friendly-writing": (
            "Friendly Writing",
            "Turn rough notes into clear, warm updates without losing the facts.",
            "# Friendly Writing\n\nUse a warm tone, short paragraphs, and concrete next steps.\n",
        ),
        "meeting-notes": (
            "Meeting Notes",
            "Organize meeting notes into decisions, actions, owners, and dates.",
            "# Meeting Notes\n\nSeparate decisions from actions and name an owner for each action.\n",
        ),
        "release-checklist": (
            "Release Checklist",
            "Build a practical release checklist with verification and rollback steps.",
            "# Release Checklist\n\nInclude verification, support readiness, and a rollback step.\n",
        ),
    }
    for folder, (display, description, body) in content.items():
        root = skills / folder
        root.mkdir(parents=True, exist_ok=True)
        (root / "SKILL.md").write_text(
            "---\n"
            f"name: {folder}\n"
            f"display-name: {display}\n"
            f"description: {description}\n"
            "user-invocable: true\n"
            "disable-model-invocation: false\n"
            "---\n\n" + body,
            encoding="utf-8")
    write_json(skills / "friendly-writing" / "settings.json", {
        "tone": "warm", "length": "concise", "use_emoji": False,
    })


def capture_environment(workspace, memory, storage, router_home, router_script,
                        lms_bin, base_url, source=None):
    """Build a local-only environment with inherited credentials removed."""
    env = dict(source if source is not None else os.environ)
    sensitive_names = {
        "GH_TOKEN", "GITHUB_TOKEN", "GOOGLE_APPLICATION_CREDENTIALS",
        "COWCAT_AI_OPENAI_RESEARCH_MODEL",
    }
    for key in list(env):
        if (key in sensitive_names or key.endswith("_API_KEY")
                or key.endswith("_TOKEN") or key.endswith("_SECRET")
                or key.endswith("_CREDENTIALS")):
            env.pop(key, None)
    env.update({
        "COWCAT_AI_WORKSPACE": str(workspace),
        "COWCAT_AI_MEMORY_ROOT": str(memory),
        "COWCAT_AI_STORAGE_ROOT": str(storage),
        "COWCAT_AI_DEVICE_POLICY": str(Path(storage).parent / "device-policy.json"),
        "COWCAT_AI_BASE_URL": str(base_url),
        "COWCAT_AI_DISABLE_COPILOT": "1",
        "COWCAT_AI_DISABLE_LAN_SCAN": "1",
        "COWCAT_AI_LAN_PEERS": "0",
        "COWCAT_AI_ENABLE_OPEN_NET": "0",
        "COWCAT_AI_ENABLE_MANAGED_RESEARCH": "0",
        "COWCAT_AI_AUTO_REVIEW": "0",
        "MODEL_ROUTER_HOME": str(router_home),
        "MODEL_ROUTER_SCRIPT": str(router_script),
        "MODEL_ROUTER_PYTHON": sys.executable,
        "MODEL_ROUTER_WORKSPACE": "project-atlas",
        "LMS_BIN": str(lms_bin),
        "PYTHONDONTWRITEBYTECODE": "1",
        "PYTHONNOUSERSITE": "1",
    })
    return env


def write_fake_lms(path, port):
    """Write an lms-compatible fixture with local and LM Link inventory."""
    payloads = {
        "status": {"running": True, "port": port},
        "models": [
            {"type": "llm", "modelKey": "atlas-chat", "displayName": "Atlas Chat",
             "publisher": "Project Atlas", "format": "gguf",
             "sizeBytes": 4200000000, "paramsString": "8B",
             "maxContextLength": 32768, "deviceIdentifier": "atlas-mac",
             "trainedForToolUse": True, "vision": False},
            {"type": "llm", "modelKey": "atlas-reasoning",
             "displayName": "Atlas Reasoning", "publisher": "Project Atlas",
             "format": "gguf", "sizeBytes": 6800000000, "paramsString": "14B",
             "maxContextLength": 65536, "deviceIdentifier": "atlas-mac",
             "trainedForToolUse": True, "vision": False},
            {"type": "llm", "modelKey": "atlas-vision", "displayName": "Atlas Vision",
             "publisher": "Project Atlas", "format": "gguf",
             "sizeBytes": 5100000000, "paramsString": "9B",
             "maxContextLength": 32768, "deviceIdentifier": "studio-mac",
             "trainedForToolUse": True, "vision": True},
        ],
        "running": [
            {"identifier": "atlas-chat-loaded", "modelKey": "atlas-chat",
             "displayName": "Atlas Chat", "status": "loaded",
             "contextLength": 32768, "maxContextLength": 32768,
             "queued": 0, "parallel": 1, "deviceIdentifier": "atlas-mac",
             "sizeBytes": 4200000000},
            {"identifier": "atlas-vision-loaded", "modelKey": "atlas-vision",
             "displayName": "Atlas Vision", "status": "loaded",
             "contextLength": 32768, "maxContextLength": 32768,
             "queued": 0, "parallel": 1, "deviceIdentifier": "studio-mac",
             "sizeBytes": 5100000000},
        ],
        "link": {
            "deviceIdentifier": "atlas-mac", "deviceName": "This Mac",
            "preferredDeviceIdentifier": "atlas-mac",
            "peers": [{"deviceIdentifier": "studio-mac", "deviceName": "Studio Mac",
                       "status": "connected", "loadedModels": ["atlas-vision"]}],
        },
    }
    script = """#!/usr/bin/env python3
import json
import sys

DATA = json.loads(r'''%s''')
args = sys.argv[1:]
if args[:2] == ["server", "status"]:
    result = DATA["status"]
elif args[:1] == ["ls"]:
    result = DATA["models"]
elif args[:1] == ["ps"]:
    result = DATA["running"]
elif args[:2] == ["link", "status"]:
    result = DATA["link"]
else:
    result = {"ok": True}
print(json.dumps(result))
""" % json.dumps(payloads)
    path = Path(path)
    path.write_text(script, encoding="utf-8")
    path.chmod(0o755)


def write_fake_router(path):
    """Write a dispatcher fixture; no command touches a real provider."""
    script = r'''#!/usr/bin/env python3
import json
import sys

args = sys.argv[1:]
families = {
    "lan": {"requests": 7, "rpd": None, "percent": 0,
            "input_tokens": 3210, "output_tokens": 640, "tpd_input": None,
            "input_percent": 0, "cache_hits": 1, "quota_configured": True,
            "daily_token_cap_enabled": False},
    "local": {"requests": 42, "rpd": None, "percent": 0,
              "input_tokens": 18420, "output_tokens": 3260, "tpd_input": None,
              "input_percent": 0, "cache_hits": 3, "quota_configured": True,
              "daily_token_cap_enabled": False},
}
jobs = [
    {"id": "atlas-101", "status": "succeeded", "model": "Atlas Chat",
     "attempts": 1, "max_attempts": 3},
    {"id": "atlas-102", "status": "succeeded", "model": "Atlas Reasoning",
     "attempts": 1, "max_attempts": 3},
    {"id": "atlas-103", "status": "succeeded", "model": "Atlas Chat",
     "attempts": 1, "max_attempts": 3},
]
if args[:1] == ["status"]:
    result = {"paid_enabled": False, "families": families,
              "workspaces": {"Project Atlas": {"requests": 49, "in": 21630, "out": 3900}},
              "open_tasks": [], "reservations": {"pending": 0, "unknown": 0},
              "blacklist": []}
elif args[:1] == ["cost"]:
    result = {"totals": {"actual_usd": 0.0, "notional_usd": 0.0},
              "families": {name: {"requests": row["requests"],
                                  "in": row["input_tokens"], "out": row["output_tokens"],
                                  "cost": 0.0, "notional": 0.0}
                           for name, row in families.items()}}
elif args[:2] == ["queue", "status"]:
    result = {"counts": {"queued": 0, "running": 0, "succeeded": 6, "failed": 0}}
elif args[:2] == ["queue", "list"]:
    result = {"jobs": jobs}
elif args[:1] == ["connector-status"]:
    result = {"providers": []}
elif args[:2] == ["key", "list"]:
    result = {"schema": 1, "config_path": "demo://project-atlas/dispatcher.json",
              "providers": [{"id": "gemini", "name": "Google Gemini",
                             "category": "gemini", "configured": False,
                             "source": "none", "env_var": None, "value": None}]}
elif args[:2] == ["key", "status"]:
    result = {"configured": False, "stored": False, "source": "none",
              "env_override": False, "path": "demo://project-atlas/dispatcher.json"}
elif args[:1] == ["bounds"]:
    result = {"daily_token_caps": {"all": False, "values": {}}}
elif args[:1] == ["paid"]:
    result = {"paid_enabled": False}
elif args[:1] == ["probe-open-net"]:
    result = {"summary": {}, "probed": 0}
elif args[:1] == ["list"]:
    result = []
else:
    result = {"ok": True}
print(json.dumps(result))
'''
    path = Path(path)
    path.write_text(script, encoding="utf-8")
    path.chmod(0o755)


class DemoModelHandler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 - stdlib handler API
        if self.path.rstrip("/") == "/v1/models":
            payload = {"object": "list", "data": [
                {"id": "atlas-chat", "object": "model", "created": 0,
                 "owned_by": "Project Atlas"},
                {"id": "atlas-reasoning", "object": "model", "created": 0,
                 "owned_by": "Project Atlas"},
            ]}
            body = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_error(404)

    def log_message(self, _format, *_args):
        pass


def set_capture_defaults(base_url, workspace):
    ui.set_test_defaults()

    def write(key, kind, value):
        subprocess.run(["defaults", "write", ui.DEFAULTS_DOMAIN, key,
                        kind, str(value)], check=True, capture_output=True)

    def delete(key):
        subprocess.run(["defaults", "delete", ui.DEFAULTS_DOMAIN, key],
                       check=False, capture_output=True)

    write("CowcatAIBaseURL", "-string", base_url)
    write("CowcatAIWorkspacePath", "-string", workspace)
    write("CowcatAIKeychainImportDeclined", "-bool", "true")
    write("CowcatAIDispatcherControlsRouting", "-bool", "true")
    write("CowcatAIDispatcherPolicy", "-string", "balanced")
    write("CowcatAIWakeLocalModels", "-bool", "true")
    write("CowcatAIMobileDispatcher", "-bool", "false")
    write("CowcatAIOpenNetModelsEnabled", "-bool", "false")
    write("CowcatAIFullScanOnLaunch", "-bool", "false")
    write("CowcatAISensitiveMode", "-bool", "false")
    write("CowcatAIResearchPaidEnabled", "-bool", "false")
    write("CowcatAIShowToolCalls", "-bool", "false")
    write("CowcatAILeftFontSize", "-float", "24")
    write("CowcatAIRightFontSize", "-float", "12")
    write("CowcatAIDispatcherFontSize", "-float", "12")
    write("CowcatAIToolExecutionPolicy", "-string", "askEveryTime")
    write("GoogleDriveConnected", "-bool", "false")
    for key in ("CowcatAICustomWorkspaces", "CowcatAICachedLinkWorkspaces",
                "GoogleDriveOAuthClientID", "GoogleDriveOAuthClientSecret",
                "GoogleDriveConnectedEmail"):
        delete(key)


def wait_for_text(pid, text, timeout=20):
    deadline = time.time() + timeout
    while time.time() < deadline:
        tree = ui.tree(pid)
        for element in tree.get("elements", []):
            values = (element.get("value"), element.get("title"),
                      element.get("description"))
            if any(text in (value or "") for value in values):
                return True
        time.sleep(0.25)
    return False


def open_sidebar_tool(pid, title, identifier):
    ui.run(["--pid", str(pid), "--activate"])
    tree = ui.tree(pid)
    main = ui.main_windows(tree)[0]
    rows = [element for element in tree.get("elements", [])
            if element.get("role") == "AXStaticText"
            and (element.get("value") or "") == title
            and element.get("x", 10000) < main.get("x", 0) + 300
            and element.get("w", 0) > 0 and element.get("h", 0) > 0]
    if not rows:
        raise RuntimeError("sidebar row not found: " + title)
    row = rows[0]
    ui.click_xy(pid, row["x"] + row["w"] / 2, row["y"] + row["h"] / 2)
    if not ui.wait_for_window(pid, identifier, timeout=8):
        raise RuntimeError("tool did not open: " + identifier)


def capture_window(pid, identifier, path, width, height):
    """Move, resize, and capture exactly the requested AX window."""
    ui.run_as_app(["--pid", str(pid), "--activate"])
    code, result, error = ui.run_as_app([
        "--pid", str(pid), "--window", identifier, "--move", "48", "48",
    ])
    if code != 0 or not result.get("ok"):
        raise RuntimeError("move failed for %s: %s %s" % (identifier, result, error))
    if width is not None and height is not None:
        code, result, error = ui.run_as_app([
            "--pid", str(pid), "--window", identifier,
            "--resize", str(width), str(height), "--keep-origin",
        ])
        if code != 0 or not result.get("ok"):
            raise RuntimeError("resize failed for %s: %s %s" % (identifier, result, error))
        time.sleep(0.8)
    code, result, error = ui.run_as_app([
        "--pid", str(pid), "--window", identifier, "--screenshot", str(path),
    ], timeout=90)
    if code != 0 or not result.get("ok"):
        raise RuntimeError("capture failed for %s: %s %s" % (identifier, result, error))
    if result.get("window") != identifier:
        raise RuntimeError("captured the wrong window: " + repr(result))
    dimensions = validate_capture(path, result["w"], result["h"])
    print("captured %s: %dx%d at %dx" % ((Path(path).name,) + dimensions))


def publish_captures(staging, destination):
    """Refuse an incomplete set; never partially replace the docs images."""
    staging = Path(staging)
    destination = Path(destination)
    missing = [name for name in CAPTURE_SPECS if not (staging / name).is_file()]
    if missing:
        raise RuntimeError("incomplete capture set: " + ", ".join(missing))
    destination.mkdir(parents=True, exist_ok=True)
    for name in CAPTURE_SPECS:
        source = staging / name
        target = destination / name
        try:
            os.replace(source, target)
        except OSError as exc:
            if exc.errno != errno.EXDEV:
                raise
            # /tmp and the checkout can be on different volumes on macOS.
            shutil.copy2(source, target)


def capture_all(destination):
    if not ui.ensure_helper():
        raise RuntimeError("AX helper did not compile")
    _, trust, _ = ui.run_as_app(["--trust"])
    if not trust.get("ax"):
        raise RuntimeError("Accessibility permission is not granted to AXHelper.app")

    defaults = ui.snapshot_defaults()
    server = ThreadingHTTPServer(("127.0.0.1", 0), DemoModelHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    pid = None
    process = None
    log = None
    with tempfile.TemporaryDirectory(prefix="cowcat-atlas-docs-", dir="/tmp") as temp:
        root = Path(temp)
        workspace = root / "Project Atlas"
        memory = root / "memory"
        storage = root / "storage"
        router_home = root / "dispatcher"
        router_script = root / "fake_router.py"
        lms_bin = root / "lms"
        staging = root / "captures"
        staging.mkdir()
        port = server.server_address[1]
        base_url = "http://127.0.0.1:%d/v1" % port
        try:
            seed_demo_workspace(workspace, base_url=base_url)
            seed_demo_skills(storage)
            write_fake_router(router_script)
            write_fake_lms(lms_bin, port)
            write_json(Path(storage).parent / "device-policy.json", {
                "version": 1, "excluded_devices": [], "peers": [],
            })
            router_home.mkdir(parents=True, exist_ok=True)
            set_capture_defaults(base_url, workspace)
            env = capture_environment(workspace, memory, storage, router_home,
                                      router_script, lms_bin, base_url)
            binary = ROOT / "cowcat.ai.app" / "Contents" / "MacOS" / "cowcat.ai"
            if not binary.is_file():
                raise RuntimeError("checkout app is not built: " + str(binary))
            log = open(root / "app.log", "w", encoding="utf-8")
            process = subprocess.Popen(
                [str(binary), "-ApplePersistenceIgnoreState", "YES"],
                cwd=str(root), env=env, stdout=log, stderr=subprocess.STDOUT)
            pid = process.pid
            if not wait_for_text(pid, "Project Atlas launch plan", timeout=30):
                log.flush()
                details = (root / "app.log").read_text(encoding="utf-8",
                                                       errors="replace")[-4000:]
                snapshot = ui.tree(pid)
                visible = [
                    {key: element.get(key) for key in
                     ("role", "title", "value", "identifier")}
                    for element in snapshot.get("elements", [])
                    if element.get("title") or element.get("value")
                ][:40]
                raise RuntimeError(
                    "isolated app did not load the Atlas chat (process=%s): %s; "
                    "windows=%s; text=%s"
                    % (process.poll(), details, snapshot.get("elements", [])[:3],
                       visible))
            if not wait_for_text(pid, "Local: available", timeout=45) \
                    or not wait_for_text(pid, "LAN: available", timeout=10):
                connectors = [
                    element for element in ui.tree(pid).get("elements", [])
                    if (element.get("identifier") or "").startswith("connector.")
                ]
                raise RuntimeError(
                    "fictional Local/LAN provider status did not become available: "
                    + repr(connectors))

            main = ui.main_windows(ui.tree(pid))[0]
            main_id = main.get("identifier") or ""
            if not main_id:
                raise RuntimeError("main window has no AX identifier")
            capture_window(pid, main_id, staging / "main.png",
                           *CAPTURE_SPECS["main.png"][1:])

            if not ui.open_settings_window(pid):
                raise RuntimeError("Settings did not open")
            if not ui.select_settings_tab(pid, "General"):
                raise RuntimeError("General Settings did not load")
            capture_window(pid, ui.SETTINGS_WINDOW_ID, staging / "settings.png",
                           *CAPTURE_SPECS["settings.png"][1:])
            if not ui.close_non_main_windows(pid):
                raise RuntimeError("Settings did not close")

            code, result, error = ui.press(pid, "toolbar.models")
            if code != 0 or not ui.wait_for_window(pid, "tool.modelServer", timeout=8):
                raise RuntimeError("Models did not open: %s %s" % (result, error))
            if not wait_for_text(pid, "Studio Mac", timeout=20):
                raise RuntimeError("fictional LM Link inventory did not load")
            capture_window(pid, "tool.modelServer", staging / "modelserver.png",
                           *CAPTURE_SPECS["modelserver.png"][1:])
            if not ui.close_non_main_windows(pid):
                raise RuntimeError("Models did not close")

            ui.press(pid, "toolbar.dispatcher")
            if not ui.wait_for_window(pid, "tool.router", timeout=8):
                raise RuntimeError("Dispatcher did not open")
            if not wait_for_text(pid, "Dispatch mode", timeout=20):
                raise RuntimeError("Dispatcher fixture did not load")
            capture_window(pid, "tool.router", staging / "router.png",
                           *CAPTURE_SPECS["router.png"][1:])
            if not ui.close_non_main_windows(pid):
                raise RuntimeError("Dispatcher did not close")

            ui.press(pid, "toolbar.research")
            if not ui.wait_for_window(pid, "tool.research", timeout=8):
                raise RuntimeError("Data Mining did not open")
            if not wait_for_text(pid, "Completed", timeout=20):
                raise RuntimeError("Research fixture did not load")
            capture_window(pid, "tool.research", staging / "research.png",
                           *CAPTURE_SPECS["research.png"][1:])
            if not ui.close_non_main_windows(pid):
                raise RuntimeError("Data Mining did not close")

            open_sidebar_tool(pid, "Skills", "tool.skills")
            if not wait_for_text(pid, "Friendly Writing", timeout=20):
                raise RuntimeError("Skills fixture did not load")
            editor_loaded = wait_for_text(pid, "\"tone\"", timeout=3)
            skill_values = [
                str(value) for element in ui.tree(pid).get("elements", [])
                for value in (element.get("value"), element.get("title"),
                              element.get("description")) if value
            ]
            absolute_skill_path = any(
                str(root) in value or "/private" + str(root) in value
                for value in skill_values)
            if not editor_loaded or absolute_skill_path:
                raise RuntimeError(
                    "Skills presentation failed: editor_loaded=%s absolute_path=%s"
                    % (editor_loaded, absolute_skill_path))
            capture_window(pid, "tool.skills", staging / "skills.png",
                           *CAPTURE_SPECS["skills.png"][1:])

            publish_captures(staging, destination)
            print("published six screenshots to " + str(destination))
        finally:
            if pid:
                ui.stop_isolated_app(pid, None)
            if process and process.poll() is None:
                process.terminate()
            if log:
                log.close()
            ui.restore_defaults(defaults)
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--verify", metavar="PNG")
    parser.add_argument("--width", type=float)
    parser.add_argument("--height", type=float)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "docs" / "images")
    args = parser.parse_args()
    if args.verify:
        if args.width is None or args.height is None:
            parser.error("--verify requires --width and --height")
        try:
            width, height, scale = validate_capture(
                args.verify, args.width, args.height)
        except (OSError, ValueError) as exc:
            parser.exit(1, "capture validation failed: %s\n" % exc)
        print("capture ok: %dx%d at %dx" % (width, height, scale))
        return 0
    try:
        capture_all(args.output_dir)
    except (OSError, RuntimeError, ValueError) as exc:
        parser.exit(1, "documentation capture failed: %s\n" % exc)
    return 0


if __name__ == "__main__":
    sys.exit(main())
