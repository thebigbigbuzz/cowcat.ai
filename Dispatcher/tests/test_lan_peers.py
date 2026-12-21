"""LAN dispatcher peer sharing: SSH-only transport, LAN-only targets,
sanitized snapshots, background watcher gating.

Run: python3 -m unittest discover -s tests -v
"""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROUTER = os.path.join(ROOT, "router.py")


def load_router(home, name="lan_peer_router"):
    prev = os.environ.get("MODEL_ROUTER_HOME")
    prev_peers = os.environ.pop("COWCAT_AI_LAN_PEERS", None)
    os.environ["MODEL_ROUTER_HOME"] = home
    try:
        spec = importlib.util.spec_from_file_location(
            name, os.path.join(ROOT, "router.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
    finally:
        if prev is None:
            os.environ.pop("MODEL_ROUTER_HOME", None)
        else:
            os.environ["MODEL_ROUTER_HOME"] = prev
        if prev_peers is not None:
            os.environ["COWCAT_AI_LAN_PEERS"] = prev_peers
    return mod


def valid_snapshot(node_id="peer12345678", name="Peer Mac"):
    return {
        "schema": 1,
        "protocol": "cowcat-lan-peer/1",
        "generated": "2026-12-19T12:00:00-08:00",
        "node": {"id": node_id, "name": name,
                 "dispatcher_version": "0.13.0", "app_version": "0.71.19"},
        "models": [{
            "id": "local:qwen3", "api_model": "qwen3", "context": 40960,
            "provider": "lmstudio-local", "capability_class": "standard",
            "capabilities": {"text": True, "tools": True, "stream": True},
        }],
        "statistics": {
            "usage": {"gemini-flash": {"requests": 2, "input_tokens": 10,
                                       "output_tokens": 5, "cost_usd": 0.0,
                                       "notional_usd": 0.001}},
            "fitness": {"gemini-flash": {"code": {
                "n": 2, "weight": 1.5, "success": 0.7, "empty_rate": 0.0,
                "truncation_rate": 0.0, "retries_per_job": 0.0,
                "p50_latency": 1.2, "p95_latency": 2.4}}},
            "queue": {"queued": 0, "running": 0, "succeeded": 3,
                      "failed": 0, "cancelled": 0, "total": 3},
        },
        "reviews": [{"ts": "2026-12-19T11:00:00-08:00",
                     "model": "gemini-3-flash", "task_class": "code",
                     "success": True, "quality": 4}],
    }


class LanPeerSnapshotTest(unittest.TestCase):
    """The outbound snapshot shares model info, statistics and reviews, and
    nothing that could carry prompts, workspace names, keys, or file paths."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lan-peers-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.state = os.path.join(self.tmp, "state")
        os.makedirs(self.state)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": "SECRETKEY-API-123"}, f)
        self.mod = load_router(self.tmp)
        today = self.mod.now_iso()
        with open(os.path.join(self.state, "usage.json"), "w") as f:
            json.dump({"version": 1, "days": {"2026-12-19": {"families": {
                "gemini-flash": {
                    "requests": 3, "input_tokens": 100, "output_tokens": 50,
                    "cost_usd": 0.01, "notional_usd": 0.02,
                    "by_ws": {"SECRET-WORKSPACE": {"requests": 3, "in": 100, "out": 50}},
                    "call_times": ["SECRET-CALLTIME"],
                    "token_times": [{"ts": "SECRET-TOKENTIME", "n": 1}]}}}}}, f)
        with open(os.path.join(self.state, "evals.json"), "w") as f:
            json.dump([{"ts": "2026-12-19T10:00:00-08:00",
                        "task_id": "tid-secret", "model": "models/gemini-3-flash",
                        "ws": "SECRET-WORKSPACE", "success": True, "quality": 4,
                        "task_class": "code",
                        "note": "SECRET NOTE /Users/you/private"}], f)
        with open(os.path.join(self.state, "local_inventory.json"), "w") as f:
            json.dump({"entries": [{
                "id": "local:qwen3", "api_model": "qwen3", "context": 40960,
                "capabilities": {"text": True, "tools": True},
                "path": "/Users/you/SECRET-PATH/model",
                "family": "lmstudio-local", "privacy": "local",
                "strengths": ["chat", "code"]}]}, f)
        with open(os.path.join(self.state, "llamaswap_inventory.json"), "w") as f:
            json.dump({"entries": [{
                "id": "llamaswap:jaspurr:gemma", "server": "jaspurr",
                "api_model": "gemma", "context": 65536,
                "capabilities": {"text": True}, "privacy": "remote",
                "base_url": "http://192.168.1.190:8080"}]}, f)
        with open(os.path.join(self.state, "fitness.json"), "w") as f:
            json.dump({"version": 1, "models": {"gemini-flash": {
                "classes": {"code": {"n": 2}},
                "events": [
                    {"ts": today, "task_class": "code", "ok": True,
                     "latency_s": 1.2, "empty": False, "truncated": False,
                     "retries": 0},
                    {"ts": today, "task_class": "code", "ok": False,
                     "latency_s": 2.4, "empty": False, "truncated": False,
                     "retries": 1}]}}}, f)
        jobs = os.path.join(self.state, "queue", "jobs")
        os.makedirs(jobs)
        with open(os.path.join(jobs, "q1.json"), "w") as f:
            json.dump({"id": "q1", "status": "queued",
                       "created": "2026-12-19T10:00:00-08:00"}, f)

    def test_snapshot_has_models_stats_reviews(self):
        snap = self.mod.lan_peer_self_snapshot()
        self.assertEqual(snap["schema"], 1)
        self.assertEqual(snap["protocol"], self.mod.LAN_PEERS_PROTOCOL)
        self.assertEqual(snap["node"]["id"], self.mod._lan_peer_self_node_id())
        ids = [m["id"] for m in snap["models"]]
        self.assertIn("local:qwen3", ids)
        self.assertIn("llamaswap:jaspurr:gemma", ids)
        local = next(m for m in snap["models"] if m["id"] == "local:qwen3")
        self.assertEqual(local["provider"], "lmstudio-local")
        self.assertNotIn("path", local)
        self.assertEqual(snap["statistics"]["usage"]["gemini-flash"]["requests"], 3)
        self.assertEqual(snap["statistics"]["usage"]["gemini-flash"]["input_tokens"], 100)
        code = snap["statistics"]["fitness"]["gemini-flash"]["code"]
        self.assertEqual(code["n"], 2)
        self.assertIn("success", code)
        self.assertEqual(snap["statistics"]["queue"]["queued"], 1)
        self.assertEqual(len(snap["reviews"]), 1)
        self.assertEqual(snap["reviews"][0], {
            "ts": "2026-12-19T10:00:00-08:00", "model": "gemini-3-flash",
            "task_class": "code", "success": True, "quality": 4})

    def test_snapshot_leaks_nothing_private(self):
        blob = json.dumps(self.mod.lan_peer_self_snapshot())
        for secret in ("SECRETKEY-API-123", "SECRET-WORKSPACE", "SECRET-CALLTIME",
                       "SECRET-TOKENTIME", "tid-secret", "SECRET NOTE",
                       "SECRET-PATH", "by_ws", "call_times", "token_times",
                       "api_key", "task_id", "base_url", "note"):
            self.assertNotIn(secret, blob)

    def test_fitness_stats_refactor_matches(self):
        direct = self.mod.fitness_stats("gemini-flash", "code")
        entry = self.mod.fitness_load()["models"]["gemini-flash"]
        via = self.mod._fitness_stats_entry("gemini-flash", entry, "code")
        for key in ("n", "success", "weight", "p50_latency", "p95_latency"):
            self.assertEqual(direct[key], via[key], key)


class SanitizeSnapshotTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lan-peers-sanitize-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.mod = load_router(self.tmp)

    def test_identity_and_protocol_validation(self):
        self.assertIsNone(self.mod._lan_peer_sanitize_snapshot("not a dict"))
        bad = valid_snapshot()
        bad["protocol"] = "cowcat-lan-peer/999"
        self.assertIsNone(self.mod._lan_peer_sanitize_snapshot(bad))
        bad = valid_snapshot()
        bad["schema"] = 2
        self.assertIsNone(self.mod._lan_peer_sanitize_snapshot(bad))
        bad = valid_snapshot()
        bad["node"]["id"] = "../../etc/passwd"
        self.assertIsNone(self.mod._lan_peer_sanitize_snapshot(bad))
        bad = valid_snapshot()
        bad["node"]["id"] = "short"
        self.assertIsNone(self.mod._lan_peer_sanitize_snapshot(bad))

    def test_allowlist_drops_unknown_and_secret_fields(self):
        payload = valid_snapshot()
        payload["models"][0].update({
            "path": "/secret/path", "base_url": "http://1.2.3.4:9999",
            "api_key": "sk-secret", "device": "x" * 500})
        payload["statistics"]["usage"]["gemini-flash"].update(
            {"by_ws": {"ws": {"requests": 1}}, "call_times": ["x"]})
        payload["statistics"]["queue"]["extra"] = 9
        payload["reviews"][0].update({
            "note": "secret note", "ws": "secret-ws", "task_id": "t1",
            "quality": 99, "success": "yes"})
        payload["reviews"].append({"model": "m2", "quality": True})
        payload["reviews"].append({"model": "m3", "quality": 5})
        out = self.mod._lan_peer_sanitize_snapshot(payload)
        self.assertIsNotNone(out)
        model = out["models"][0]
        # `device` identifies a user's hardware, so the allowlist omits it
        # entirely rather than truncating it.
        for banned in ("path", "base_url", "api_key", "device"):
            self.assertNotIn(banned, model)
        self.assertNotIn("by_ws", out["statistics"]["usage"]["gemini-flash"])
        self.assertNotIn("call_times", out["statistics"]["usage"]["gemini-flash"])
        self.assertNotIn("extra", out["statistics"]["queue"])
        self.assertEqual(out["reviews"][0], {
            "model": "gemini-3-flash", "ts": "2026-12-19T11:00:00-08:00",
            "task_class": "code"})
        self.assertEqual(len(out["reviews"]), 3)
        self.assertEqual(out["reviews"][2], {"model": "m3", "quality": 5})
        blob = json.dumps(out)
        for banned in ("secret note", "secret-ws", "t1", "sk-secret",
                       "/secret/path", "1.2.3.4"):
            self.assertNotIn(banned, blob)

    def test_caps_list_sizes_and_total_bytes(self):
        payload = valid_snapshot()
        payload["models"] = [
            {"id": "m%04d" % i, "api_model": "a" * 200, "name": "b" * 200}
            for i in range(500)]
        payload["reviews"] = [{"model": "m%04d" % i, "quality": 3,
                               "task_class": "chat"} for i in range(500)]
        payload["statistics"]["fitness"] = {
            "f%03d" % i: {"code": {"n": 1, "success": 0.5}} for i in range(300)}
        out = self.mod._lan_peer_sanitize_snapshot(payload)
        if out is not None:
            self.assertLessEqual(len(out["models"]), 200)
            self.assertLessEqual(len(out["reviews"]), 200)
            self.assertLessEqual(len(out["statistics"]["fitness"]), 100)
            self.assertLessEqual(
                len(json.dumps(out).encode("utf-8")), self.mod.LAN_PEERS_MAX_BYTES)
        junk = valid_snapshot()
        junk["models"] = [None, 7, {"id": 12}, {"id": ""}] + junk["models"]
        junk["reviews"] = ["x", None, {"model": ""}]
        junk["statistics"] = {"usage": [], "fitness": {"a": "b"}, "queue": 1}
        out = self.mod._lan_peer_sanitize_snapshot(junk)
        self.assertIsNotNone(out)
        self.assertEqual([m["id"] for m in out["models"]], ["local:qwen3"])

    def test_model_sanitizer_only_allows_known_caps(self):
        row = self.mod._lan_peer_sanitize_model({
            "id": "m1", "capabilities": {"text": True, "evil": True,
                                         "tools": "yes"},
            "strengths": ["chat"] * 20, "context": -5})
        self.assertEqual(row["capabilities"], {"text": True})
        self.assertEqual(len(row["strengths"]), 8)
        self.assertNotIn("context", row)


class LanAddressGuardTest(unittest.TestCase):
    """Never a WAN connection: the target must be a LAN name that resolves to
    a LAN literal, and ssh is pinned to that literal with relaying disabled."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lan-peers-addr-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        self.mod = load_router(self.tmp)

    def test_lan_ip_classification(self):
        lan = ["127.0.0.1", "192.168.1.113", "10.0.0.1", "172.16.0.1",
               "169.254.1.1", "::1", "fe80::1", "fd00::1"]
        wan = ["8.8.8.8", "100.64.0.1", "172.32.0.1", "1.1.1.1",
               "2600:1702:7990::1", "2001:4860:4860::8888", "not-an-ip"]
        for ip in lan:
            self.assertTrue(self.mod._is_lan_ip_address(ip), ip)
        for ip in wan:
            self.assertFalse(self.mod._is_lan_ip_address(ip), ip)

    def test_wan_hostname_refused_before_dns_lookup(self):
        for hostname in ("github.com", "example.com", "8.8.8.8", "100.64.1.2"):
            with mock.patch.object(self.mod, "_ssh_g",
                                   return_value={"hostname": hostname, "user": "b",
                                                 "port": "22"}), \
                 mock.patch.object(self.mod.socket, "getaddrinfo",
                                   side_effect=AssertionError("must not resolve")):
                result = self.mod._resolve_lan_ssh_target("some-alias")
                self.assertEqual(result.get("error"), "not_lan_host", hostname)

    def test_local_name_resolving_to_wan_is_refused(self):
        with mock.patch.object(self.mod, "_ssh_g",
                               return_value={"hostname": "box.local", "user": "b",
                                             "port": "22"}), \
             mock.patch.object(self.mod.socket, "getaddrinfo",
                               return_value=[(99, 1, 6, "", ("8.8.8.8", 0)),
                                             (99, 1, 6, "", ("2600:1::1", 0, 0, 0))]):
            result = self.mod._resolve_lan_ssh_target("box")
            self.assertEqual(result.get("error"), "resolved_wan")

    def test_local_name_picks_lan_ipv4_over_global_ipv6(self):
        rows = [(99, 1, 6, "", ("2600:1702:7990::9", 0, 0, 0)),
                (99, 1, 6, "", ("fe80::1", 0, 0, 0)),
                (99, 1, 6, "", ("192.168.1.113", 0))]
        with mock.patch.object(self.mod, "_ssh_g",
                               return_value={"hostname": "mac-mini.local",
                                             "user": "bunger", "port": "2222"}), \
             mock.patch.object(self.mod.socket, "getaddrinfo", return_value=rows):
            target = self.mod._resolve_lan_ssh_target("mini")
        self.assertEqual(target["ip"], "192.168.1.113")
        self.assertEqual(target["port"], 2222)
        self.assertEqual(target["alias"], "mini")
        self.assertEqual(target["hostname"], "mac-mini.local")

    def test_literal_lan_ip_needs_no_dns(self):
        with mock.patch.object(self.mod, "_ssh_g",
                               return_value={"hostname": "192.168.1.5",
                                             "user": "b", "port": "22"}), \
             mock.patch.object(self.mod.socket, "getaddrinfo",
                               side_effect=AssertionError("must not resolve")):
            target = self.mod._resolve_lan_ssh_target("peer")
            self.assertEqual(target["ip"], "192.168.1.5")

    def test_invalid_hostnames_rejected(self):
        for bad in ("-oProxyCommand=evil", "a b", "host;rm -rf /", "host`x`"):
            self.assertEqual(
                self.mod._resolve_lan_ssh_target(bad).get("error"), "invalid_host")

    def test_ssh_options_pin_lan_ip_and_disable_relay(self):
        target = {"alias": "mini", "hostname": "mac-mini.local",
                  "ip": "192.168.1.113", "port": 22, "user": "bunger"}
        opts = self.mod._lan_peer_ssh_options(target)
        joined = " ".join(opts)
        for expected in ("BatchMode=yes", "StrictHostKeyChecking=yes",
                         "HostName=192.168.1.113",
                         "HostKeyAlias=mac-mini.local", "Port=22",
                         "ProxyCommand=none", "ProxyJump=none",
                         "ControlMaster=no", "ForwardAgent=no",
                         "ClearAllForwardings=yes", "PermitLocalCommand=no",
                         "RequestTTY=no", "RemoteCommand=none", "User=bunger"):
            self.assertIn(expected, joined)
        opt_map = {}
        for i in range(0, len(opts) - 1, 2):
            if opts[i] == "-o":
                k, _, v = opts[i + 1].partition("=")
                opt_map[k] = v
        self.assertEqual(opt_map["HostName"], "192.168.1.113")
        self.assertEqual(opt_map["ProxyCommand"], "none")
        self.assertEqual(opt_map["ProxyJump"], "none")

    def test_exec_refuses_non_lan_target_without_spawning_ssh(self):
        with mock.patch.object(self.mod.subprocess, "run",
                               side_effect=AssertionError("must not spawn ssh")):
            result = self.mod._ssh_peer_exec(
                {"alias": "x", "hostname": "x.local", "ip": "8.8.8.8",
                 "port": 22, "user": "b"}, "echo hi")
        self.assertEqual(result, {"ok": False, "error": "non_lan_target"})

    def test_remote_command_is_fixed_and_has_no_input(self):
        text = self.mod._lan_peer_remote_command("snapshot")
        self.assertIn("peers snapshot --json", text)
        self.assertIn("/Applications/cowcat.ai.app/Contents/Resources/Dispatcher/router.py", text)


class SyncOrchestrationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lan-peers-sync-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"lan_peers": {"enabled": True, "auto_discover": False,
                                     "hosts": ["peer-a"]}}, f)
        self.mod = load_router(self.tmp)

    def test_pull_and_push_store_peer(self):
        remote = valid_snapshot(node_id="peer12345678", name="Mac mini")
        target = {"alias": "peer-a", "hostname": "peer-a.local",
                  "ip": "192.168.1.50", "port": 22, "user": "bunger"}
        calls = []

        def fake_exec(t, cmd, stdin_bytes=None, timeout=8.0):
            calls.append((cmd, stdin_bytes))
            if "peers snapshot" in cmd:
                return {"ok": True, "json": remote}
            if "peers ingest" in cmd:
                payload = json.loads(stdin_bytes.decode("utf-8"))
                self.assertEqual(payload["protocol"], self.mod.LAN_PEERS_PROTOCOL)
                return {"ok": True, "json": {"schema": 1, "stored": True}}
            return {"ok": False, "error": "unexpected"}

        with mock.patch.object(self.mod, "_resolve_lan_ssh_target",
                               return_value=dict(target)), \
             mock.patch.object(self.mod, "_ssh_peer_exec", side_effect=fake_exec):
            result = self.mod.lan_peer_sync_once(force=True)
        self.assertEqual(result["peer_count"], 1)
        self.assertEqual(len(calls), 2)
        host = result["hosts"][0]
        self.assertTrue(host["ok"])
        self.assertTrue(host["pulled"])
        self.assertTrue(host["pushed"])
        pushed = json.loads(calls[1][1].decode("utf-8"))
        self.assertEqual(pushed["node"]["id"], self.mod._lan_peer_self_node_id())
        with open(os.path.join(self.tmp, "state", "lan_peers.json")) as fh:
            state = json.load(fh)
        self.assertIn("peer12345678", state["peers"])
        rec = state["peers"]["peer12345678"]
        self.assertEqual(rec["node"]["name"], "Mac mini")
        self.assertEqual(len(rec["models"]), 1)
        self.assertEqual(rec["statistics"]["queue"]["succeeded"], 3)
        summary = self.mod.lan_peer_status_summary()
        self.assertEqual(summary["peers"][0]["name"], "Mac mini")
        self.assertEqual(summary["peers"][0]["models"], 1)
        self.assertEqual(summary["peers"][0]["model_ids"], ["local:qwen3"])

    def test_wan_candidate_never_reaches_ssh(self):
        with mock.patch.object(self.mod, "_ssh_g",
                               return_value={"hostname": "8.8.8.8",
                                             "user": "b", "port": "22"}), \
             mock.patch.object(self.mod, "_ssh_peer_exec",
                               side_effect=AssertionError("must not exec ssh")):
            result = self.mod.lan_peer_sync_once(force=True)
        self.assertEqual(result["peer_count"], 0)
        self.assertFalse(result["hosts"][0]["ok"])
        self.assertEqual(result["hosts"][0]["error"], "not_lan_host")

    def test_push_only_counts_when_remote_stored(self):
        target = {"alias": "peer-a", "hostname": "peer-a.local",
                  "ip": "192.168.1.50", "port": 22, "user": "bunger"}

        def fake_exec(t, cmd, stdin_bytes=None, timeout=8.0):
            if "peers snapshot" in cmd:
                return {"ok": False, "error": "ssh_127: dispatcher router not found"}
            return {"ok": True, "json": {"schema": 1, "stored": True}}

        with mock.patch.object(self.mod, "_resolve_lan_ssh_target",
                               return_value=dict(target)), \
             mock.patch.object(self.mod, "_ssh_peer_exec", side_effect=fake_exec):
            result = self.mod.lan_peer_sync_once(force=True)
        host = result["hosts"][0]
        self.assertTrue(host["ok"])
        self.assertFalse(host["pulled"])
        self.assertTrue(host["pushed"])

    def test_failed_auto_host_backs_off(self):
        target_result = {"alias": "peer-a", "hostname": "peer-a.local",
                         "ip": "192.168.1.50", "port": 22, "user": "bunger"}
        with mock.patch.dict(os.environ, {"USER": "bunger"}), \
             mock.patch.object(self.mod, "_lan_peer_candidates",
                               return_value=["peer-a"]), \
             mock.patch.object(self.mod, "_lan_peers_config",
                               return_value={"enabled": True, "hosts": [],
                                             "auto_discover": True,
                                             "interval": 60.0, "name": None}), \
             mock.patch.object(self.mod, "_resolve_lan_ssh_target",
                               return_value=dict(target_result)), \
             mock.patch.object(self.mod, "_ssh_peer_exec",
                               return_value={"ok": False, "error": "ssh_255: timeout"}) as ex:
            self.mod.lan_peer_sync_once(force=True)
            self.assertEqual(ex.call_count, 2)
            self.mod.lan_peer_sync_once(force=False)
            self.assertEqual(ex.call_count, 2)


class IngestAndWatchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="lan-peers-ingest-")
        self.addCleanup(lambda: __import__("shutil").rmtree(self.tmp, True))
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"lan_peers": {"enabled": True, "auto_discover": False,
                                     "hosts": []}}, f)

    def run_cli(self, args, stdin_text=None):
        env = dict(os.environ, MODEL_ROUTER_HOME=self.tmp)
        env.pop("COWCAT_AI_LAN_PEERS", None)
        return subprocess.run(
            [sys.executable, "-B", ROUTER, "peers"] + list(args),
            input=stdin_text, capture_output=True, text=True, timeout=30, env=env)

    def test_ingest_sanitizes_and_stores(self):
        payload = valid_snapshot(node_id="peerabcdef12", name="Laptop")
        payload["models"][0]["path"] = "/Users/you/secret"
        payload["reviews"][0]["note"] = "secret note"
        p = self.run_cli(["ingest", "--json"], stdin_text=json.dumps(payload))
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertTrue(out["stored"])
        with open(os.path.join(self.tmp, "state", "lan_peers.json")) as fh:
            state = json.load(fh)
        self.assertIn("peerabcdef12", state["peers"])
        blob = json.dumps(state)
        self.assertNotIn("/Users/you/secret", blob)
        self.assertNotIn("secret note", blob)

    def test_ingest_rejects_own_snapshot_and_bad_protocol(self):
        snap = self.run_cli(["snapshot", "--json"])
        self.assertEqual(snap.returncode, 0, snap.stderr)
        p = self.run_cli(["ingest", "--json"], stdin_text=snap.stdout)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertFalse(json.loads(p.stdout)["stored"])
        bad = valid_snapshot()
        bad["protocol"] = "nope"
        p = self.run_cli(["ingest", "--json"], stdin_text=json.dumps(bad))
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(json.loads(p.stderr)["error"], "peer_share")

    def test_ingest_rejects_oversized_input(self):
        p = self.run_cli(["ingest", "--json"], stdin_text="{" + "x" * (600 * 1024))
        self.assertNotEqual(p.returncode, 0)

    def test_status_and_sync_cli_accept_json(self):
        p = self.run_cli(["status", "--json"])
        self.assertEqual(p.returncode, 0, p.stderr)
        doc = json.loads(p.stdout)
        self.assertEqual(doc["transport"], "ssh-lan-only")
        self.assertEqual(doc["protocol"], "cowcat-lan-peer/1")
        p = self.run_cli(["sync", "--json"])
        self.assertEqual(p.returncode, 0, p.stderr)
        doc = json.loads(p.stdout)
        self.assertTrue(doc["enabled"])
        self.assertEqual(doc["hosts"], [])

    def test_ssh_config_alias_parsing_skips_unsafe_entries(self):
        home = os.path.join(self.tmp, "home")
        os.makedirs(os.path.join(home, ".ssh"))
        with open(os.path.join(home, ".ssh", "config"), "w") as f:
            f.write(
                "Host mini\n  HostName mac-mini.local\n  User bunger\n\n"
                "Host box-a box-b\n  HostName box-a.local\n\n"
                "Host mobile\n  HostName phone.local\n  RequestTTY yes\n"
                "  RemoteCommand screen -r x\n\n"
                "Host jumped\n  HostName jump.local\n  ProxyJump bastion\n\n"
                "Host tunneled\n  HostName tun.local\n  LocalForward 8080 127.0.0.1:80\n\n"
                "Host *\n  ServerAliveInterval 15\n")
        mod = load_router(self.tmp)
        with mock.patch.dict(os.environ, {"HOME": home}):
            aliases = mod._ssh_config_host_aliases()
        self.assertEqual(aliases, ["mini", "box-a", "box-b"])

    def test_autostart_gates(self):
        mod = load_router(self.tmp)
        with mock.patch.dict(os.environ, {"MODEL_ROUTER_HOME": self.tmp}), \
             mock.patch.object(mod.subprocess, "Popen",
                               side_effect=AssertionError("must not spawn")):
            self.assertFalse(mod._lan_peer_ensure_watcher())
        saved_home = mod.HOME_DIR
        mod.HOME_DIR = mod.SKILL_DIR
        try:
            with mock.patch.object(mod.subprocess, "Popen",
                                   side_effect=AssertionError("must not spawn")):
                os.environ.pop("MODEL_ROUTER_HOME", None)
                self.assertFalse(mod._lan_peer_ensure_watcher())
        finally:
            mod.HOME_DIR = saved_home
        mod.HOME_DIR = os.path.join(self.tmp, "installed")
        try:
            with mock.patch.dict(os.environ, {"COWCAT_AI_LAN_PEERS": "0"}):
                os.environ.pop("MODEL_ROUTER_HOME", None)
                self.assertFalse(mod._lan_peer_ensure_watcher())
        finally:
            mod.HOME_DIR = saved_home

    def test_watch_once_runs_a_sync_pass(self):
        mod = load_router(self.tmp)
        with mock.patch.object(mod, "lan_peer_sync_once",
                               return_value={"schema": 1, "peer_count": 0,
                                             "hosts": []}) as sync:
            rc = mod.cmd_peers_watch(SimpleNamespace(once=True, json=False))
        self.assertEqual(rc, 0)
        sync.assert_called_once_with(force=True)


class PeerAccessClassificationTest(unittest.TestCase):
    """A host without the dispatcher installed is not a broken connection."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="peer-class-")
        self.mod = load_router(self.tmp, name="lan_peer_class_%d" % abs(hash(self.tmp)))
        self.target = {"alias": "jaspurr", "hostname": "jaspurr.local",
                       "ip": "192.168.1.190", "port": 22}

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_missing_dispatcher_is_classified(self):
        fake = SimpleNamespace(
            returncode=127, stdout=b"",
            stderr=b"cowcat-no-dispatcher python=/usr/bin/python3 searched: /x/router.py")
        with mock.patch.object(self.mod.subprocess, "run", return_value=fake):
            res = self.mod._ssh_peer_exec(
                self.target, self.mod._lan_peer_remote_command("snapshot"))
        self.assertFalse(res["ok"])
        self.assertEqual(res["error"], "no_dispatcher")

    def test_other_ssh_failures_stay_ssh_failures(self):
        fake = SimpleNamespace(returncode=255, stdout=b"",
                               stderr=b"ssh: connect to host: Connection refused")
        with mock.patch.object(self.mod.subprocess, "run", return_value=fake):
            res = self.mod._ssh_peer_exec(
                self.target, self.mod._lan_peer_remote_command("snapshot"))
        self.assertFalse(res["ok"])
        self.assertTrue(res["error"].startswith("ssh_255"), res["error"])

    def test_remote_probe_reports_what_it_searched(self):
        cmd = self.mod._lan_peer_remote_command("snapshot")
        self.assertIn("cowcat-no-dispatcher", cmd)
        self.assertIn(".local/share/cowcat.ai", cmd)
        self.assertIn("peers snapshot --json", cmd)

    def test_ssh_options_pin_the_validated_address(self):
        opts = self.mod._lan_peer_ssh_options(self.target)
        self.assertIn("HostName=192.168.1.190", opts)
        self.assertIn("ProxyCommand=none", opts)
        self.assertIn("ForwardAgent=no", opts)


if __name__ == "__main__":
    unittest.main()
