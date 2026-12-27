"""Provider-contract tests: capability provenance, learned quirks, re-evaluation.

Every provider must have first-class access. A capability the provider does not
publish is unknown (None), not false; only an explicit False rejects a routed
requirement, and fresh measurements from real calls override the static claim
until they expire.
"""

import http.server
import importlib.util
import json
from datetime import datetime, timedelta, timezone
import os
import threading
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.error
import urllib.request

try:
    from _support import clean_env
    from _router_support import _GetServer
except ImportError:  # package-style import
    from ._support import clean_env
    from ._router_support import _GetServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def load_router():
    spec = importlib.util.spec_from_file_location(
        "router_contracts_%d" % os.getpid(), os.path.join(ROOT, "router.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class CapabilityModelTest(unittest.TestCase):
    def setUp(self):
        self.mod = load_router()
        self.tmp = tempfile.mkdtemp(prefix="provider-capabilities-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        # Redirect capability state so tests never touch the real state dir.
        self.mod.STATE_DIR = self.tmp
        self.mod.LOCK_PATH = os.path.join(self.tmp, ".lock")
        self.mod.CAPABILITY_OBS_PATH = os.path.join(
            self.tmp, "capability_observations.json")
        self.mod.OPEN_NET_PROBE_PATH = os.path.join(
            self.tmp, "open_net_probe.json")

    def test_absent_metadata_is_unknown_not_false(self):
        caps, sources = self.mod.open_net_capabilities({
            "supported_parameters": None,
            "input_modalities": None,
        })
        self.assertIsNone(caps["tools"])
        self.assertIsNone(caps["json"])
        self.assertIsNone(caps["vision"])
        self.assertEqual(sources["tools"], "unknown")
        self.assertEqual(sources["json"], "unknown")
        self.assertEqual(sources["vision"], "unknown")

    def test_authoritative_parameters_are_measured_claims(self):
        caps, sources = self.mod.open_net_capabilities({
            "supported_parameters": ["tools", "response_format", "temperature"],
            "input_modalities": ["text", "image"],
        })
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])
        self.assertTrue(caps["vision"])
        self.assertEqual(sources["tools"], "provider_metadata")
        self.assertEqual(sources["vision"], "provider_metadata")

        caps, _ = self.mod.open_net_capabilities({
            "supported_parameters": ["temperature"],
            "input_modalities": ["text"],
        })
        self.assertFalse(caps["tools"])
        self.assertFalse(caps["json"])
        self.assertFalse(caps["vision"])

    def test_probe_preserves_whether_metadata_was_published(self):
        with _GetServer(ids=("m1",)) as server:
            ep = {"id": "stub", "name": "Stub", "key_env": "OPEN_NET_TEST_KEY",
                  "base_url": "http://127.0.0.1:%d/v1" % server.port}
            res = self.mod.probe_open_network(ep)
        self.assertEqual(res["kind"], "ok")
        meta = res["model_meta"]["m1"]
        self.assertIsNone(meta["supported_parameters"])
        self.assertIsNone(meta["input_modalities"])
        self.assertIsNone(meta["output_modalities"])

    def test_merge_records_unknown_capabilities_and_sources(self):
        mod = self.mod
        os.environ["OPEN_NET_TEST_KEY"] = "k"
        self.addCleanup(os.environ.pop, "OPEN_NET_TEST_KEY", None)
        ep = {"id": "stubnet", "name": "Stub", "key_env": "OPEN_NET_TEST_KEY",
              "base_url": "https://stubnet.invalid/v1"}
        reg = {"open_networks": {"endpoints": [ep]}, "open-net": {"models": []}}
        results = {"stubnet": {
            "kind": "ok", "models": ["m1"],
            "model_meta": {"m1": {"supported_parameters": None,
                                  "input_modalities": None}},
        }}
        mod.merge_open_networks(reg, results)
        model = reg["open-net"]["models"][0]
        self.assertIsNone(model["capabilities"]["tools"])
        self.assertIsNone(model["capabilities"]["json"])
        self.assertIsNone(model["capabilities"]["vision"])
        self.assertEqual(model["capability_sources"]["tools"], "unknown")

    def test_learned_observation_overrides_claim_and_expires(self):
        mod = self.mod
        model = "open:groq:llama-3.3-70b"
        self.assertIsNone(mod.learned_capability(model, "tools"))
        mod.record_capability_observation(model, "tools", True, "tools accepted")
        self.assertTrue(mod.learned_capability(model, "tools"))
        # A fresh measurement beats a stale/incorrect registry claim.
        self.assertTrue(mod.effective_capability(
            model, {"tools": False}, "tools"))
        # Observations expire so capabilities are re-evaluated regularly.
        with open(mod.CAPABILITY_OBS_PATH) as f:
            data = json.load(f)
        data["models"][model]["tools"]["observed"] = \
            "2020-01-01T00:00:00+00:00"
        with open(mod.CAPABILITY_OBS_PATH, "w") as f:
            json.dump(data, f)
        self.assertIsNone(mod.learned_capability(model, "tools"))
        self.assertFalse(mod.effective_capability(
            model, {"tools": False}, "tools"))

    def test_active_observation_refreshes_instead_of_expiring(self):
        mod = self.mod
        model = "open:groq:llama-3.3-70b"
        mod.record_capability_observation(model, "tools", True, "accepted")
        with open(mod.CAPABILITY_OBS_PATH) as f:
            data = json.load(f)
        # Inside the 14-day TTL, but past the 24-hour refresh window.
        stale = (datetime.now(timezone.utc)
                 - timedelta(days=2)).isoformat()
        data["models"][model]["tools"]["observed"] = stale
        with open(mod.CAPABILITY_OBS_PATH, "w") as f:
            json.dump(data, f)
        mod.record_capability_observation(model, "tools", True, "accepted")
        with open(mod.CAPABILITY_OBS_PATH) as f:
            refreshed = json.load(f)["models"][model]["tools"]["observed"]
        self.assertNotEqual(refreshed, stale)
        self.assertTrue(mod.learned_capability(model, "tools"))

    def test_provider_rejection_is_recorded_as_measurement(self):
        mod = self.mod
        model = "open:nvidia:meta/llama"
        mod._learn_capability_from_error(
            model, "tools is not supported by this model",
            tools_sent=True)
        self.assertFalse(mod.learned_capability(model, "tools"))
        mod.record_capability_observation(model, "tools", True, "accepted")
        self.assertTrue(mod.learned_capability(model, "tools"))

    def test_legacy_overlay_claims_without_provenance_become_unknown(self):
        mod = self.mod
        mod.DISCOVERY_OVERLAY_PATH = os.path.join(self.tmp, "overlay.json")
        with open(mod.DISCOVERY_OVERLAY_PATH, "w") as f:
            json.dump({"version": 1, "updated": "2026-12-23", "providers": {
                "open-net": {"models": [{
                    "id": "open:groq:llama", "api_model": "llama",
                    "endpoint": "groq", "family": "open-net",
                    "capabilities": {"text": True, "vision": False,
                                     "tools": False, "json": True,
                                     "stream": True}},
                    {"id": "open:openrouter:tool-model",
                     "api_model": "tool-model", "endpoint": "openrouter",
                     "family": "open-net",
                     "capabilities": {"text": True, "vision": True,
                                      "tools": True, "json": True,
                                      "stream": True}}]},
                "gemini": {"models": [{
                    "name": "models/gemini-new-lite", "family": "gemini-flash-lite",
                    "capabilities": {"text": True, "vision": True,
                                     "tools": False, "json": True,
                                     "stream": True}}]},
            }}, f)
        reg = mod.registry_with_discovery(
            {"gemini": {"models": []}, "open-net": {"models": []}})
        open_models = {m["id"]: m for m in reg["open-net"]["models"]}
        groq = open_models["open:groq:llama"]
        self.assertIsNone(groq["capabilities"]["tools"])
        self.assertIsNone(groq["capabilities"]["json"])
        self.assertIsNone(groq["capabilities"]["vision"])
        self.assertEqual(groq["capability_sources"]["tools"], "unknown")
        # A legacy true claim was authoritative-or-optimistic; keep it.
        self.assertTrue(open_models["open:openrouter:tool-model"]
                        ["capabilities"]["tools"])
        gem = reg["gemini"]["models"][0]
        self.assertIsNone(gem["capabilities"]["tools"])
        self.assertIsNone(gem["capabilities"]["json"])

    def test_probe_staleness_and_if_stale_skip(self):
        mod = self.mod
        self.assertTrue(mod.open_net_probe_stale(3600))  # never probed
        with open(mod.OPEN_NET_PROBE_PATH, "w") as f:
            json.dump({"fetched": mod.now_iso(), "results": {}}, f)
        self.assertFalse(mod.open_net_probe_stale(3600))
        self.assertLess(mod.open_net_probe_age_seconds(), 60)


class OpenAIMessageContractTest(unittest.TestCase):
    def setUp(self):
        self.mod = load_router()

    def test_legacy_function_call_and_reasoning_details_normalize(self):
        reply, reasoning, finish, calls = self.mod._openai_message({
            "choices": [{
                "message": {
                    "role": "assistant",
                    "content": None,
                    "reasoning_details": [
                        {"type": "reasoning.text", "text": "think "},
                        {"type": "reasoning.summary", "summary": "more"},
                    ],
                    "function_call": {
                        "name": "read_file",
                        "arguments": {"path": "a.txt"},  # object, not string
                    },
                },
                "finish_reason": "max_output_tokens",
            }]
        })
        self.assertEqual(reasoning, "think more")
        self.assertTrue(self.mod.finish_is_truncated(finish))
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["function"]["name"], "read_file")
        self.assertIsInstance(calls[0]["function"]["arguments"], str)
        self.assertTrue(calls[0]["id"].startswith("call_"))

    def test_tool_calls_keep_ids_and_stringify_arguments(self):
        _, _, _, calls = self.mod._openai_message({
            "choices": [{
                "message": {"tool_calls": [{
                    "id": "call_abc", "type": "function",
                    "function": {"name": "x", "arguments": "{}"}}]},
                "finish_reason": "stop",
            }]
        })
        self.assertEqual(calls[0]["id"], "call_abc")

    def test_copilot_responses_maps_every_cap_key(self):
        mod = self.mod
        for key in ("max_tokens", "max_completion_tokens",
                    "max_output_tokens"):
            out = mod._copilot_responses_body({
                "model": "m", "messages": [], key: 17})
            self.assertEqual(out["max_output_tokens"], 17, key)

    def test_truncation_and_usage_shapes(self):
        mod = self.mod
        for reason in ("length", "max_tokens", "max_output_tokens",
                       "MAX_TOKENS", "length"):
            self.assertTrue(mod.finish_is_truncated(reason), reason)
        for reason in ("stop", "tool_calls", "STOP", None, ""):
            self.assertFalse(mod.finish_is_truncated(reason), reason)
        self.assertEqual(mod._usage_tokens(
            {"prompt_tokens": 3, "completion_tokens": 2}), (3, 2))
        self.assertEqual(mod._usage_tokens(
            {"input_tokens": 5, "output_tokens": 4}), (5, 4))


class DispatchNeedsTest(unittest.TestCase):
    """`dispatch --needs tools` must not reject providers that merely omit
    parameter metadata, while still honoring authoritative/measured False."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="provider-dispatch-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        with open(os.path.join(ROOT, "registry.json")) as f:
            reg = json.load(f)
        for provider in ("gemini", "lmstudio-cloud", "lmstudio-local",
                         "llamaswap"):
            reg[provider] = {"models": []}
        reg["open_networks"] = {"endpoints": [{
            "id": "stubnet", "name": "Stub",
            "base_url": "https://stubnet.invalid/v1",
            "key_env": "OPEN_NET_TEST_KEY"}]}
        reg["open-net"] = {"models": [
            {"id": "open:stubnet:unknown-tools", "name": "open:stubnet:unknown-tools",
             "api_model": "unknown-tools", "endpoint": "stubnet",
             "family": "open-net", "tier": "free", "kind": "chat",
             "capabilities": {"text": True, "vision": None, "tools": None,
                              "json": None, "stream": True},
             "capability_sources": {"tools": "unknown", "json": "unknown",
                                    "vision": "unknown"},
             "privacy": "hosted", "strengths": ["chat"]},
            {"id": "open:stubnet:no-tools", "name": "open:stubnet:no-tools",
             "api_model": "no-tools", "endpoint": "stubnet",
             "family": "open-net", "tier": "free", "kind": "chat",
             "capabilities": {"text": True, "vision": False, "tools": False,
                              "json": False, "stream": True},
             "capability_sources": {"tools": "provider_metadata",
                                    "json": "provider_metadata",
                                    "vision": "provider_metadata"},
             "privacy": "hosted", "strengths": ["chat"]},
        ]}
        with open(os.path.join(self.tmp, "registry.json"), "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": ""}, f)

    def run_router(self, *args, env=None):
        full_env = clean_env({
            "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1",
            "COWCAT_AI_ENABLE_OPEN_NET": "1",
            "OPEN_NET_TEST_KEY": "k",
            "PYTHONDONTWRITEBYTECODE": "1",
        })
        if env:
            full_env.update(env)
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              timeout=60, env=full_env)

    def test_unknown_tools_is_admissible_but_false_is_rejected(self):
        p = self.run_router("dispatch", "--task", "use a tool to fetch data",
                            "--needs", "tools", "--policy", "balanced",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        chosen = [payload["primary"]["model"]] + [
            f["model"] for f in payload.get("fallbacks", [])]
        self.assertIn("open:stubnet:unknown-tools", chosen)
        self.assertNotIn("open:stubnet:no-tools", chosen)
        self.assertIn("tools capability unverified",
                      payload["primary"].get("rationale") or "")

    def test_learned_false_blocks_a_previously_unknown_model(self):
        os.makedirs(os.path.join(self.tmp, "state"), exist_ok=True)
        with open(os.path.join(self.tmp, "state",
                               "capability_observations.json"), "w") as f:
            json.dump({"version": 1, "models": {
                "open:stubnet:unknown-tools": {
                    "tools": {"value": False,
                              "observed": datetime.now(timezone.utc).isoformat(),
                              "evidence": "tools not supported"}},
            }}, f)
        p = self.run_router("dispatch", "--task", "use a tool to fetch data",
                            "--needs", "tools", "--policy", "balanced",
                            "--json")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("no_eligible_models", p.stderr)


class _CatalogServer:
    """Serve one catalogue JSON payload at an exact path."""

    def __init__(self, payload, path="/v1/models"):
        self.payload = payload
        self.path = path
        self.last_path = None
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                outer.last_path = self.path
                if self.path != outer.path:
                    self.send_response(404)
                    self.end_headers()
                    return
                body = json.dumps(outer.payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._srv.server_address[1]
        threading.Thread(target=self._srv.serve_forever, daemon=True).start()

    def base(self):
        return "http://127.0.0.1:%d" % self.port

    def close(self):
        self._srv.shutdown()


class OpenNetProviderMetadataTest(unittest.TestCase):
    """Every WAN provider exposes its catalogue through the shape it really uses."""

    def setUp(self):
        self.mod = load_router()

    def _meta(self, row):
        return self.mod._open_net_model_meta(row)

    def test_registry_covers_every_first_class_open_provider(self):
        with open(os.path.join(ROOT, "registry.json")) as f:
            reg = json.load(f)
        endpoints = {e["id"]: e for e in reg["open_networks"]["endpoints"]}
        expected = {"openrouter", "groq", "cerebras", "together", "mistral",
                    "deepinfra", "huggingface", "nvidia"}
        self.assertEqual(set(endpoints), expected)
        self.assertNotIn("github", endpoints)  # retired; Copilot is first-class now
        self.assertEqual(endpoints["deepinfra"]["models_path"],
                         "/v1/openai/models?filter=with_meta")
        for eid, endpoint in endpoints.items():
            self.assertTrue(endpoint["base_url"].startswith("https://"))
            self.assertTrue(endpoint.get("key_env"), eid)
            self.assertIn(eid, self.mod.PROVIDER_CLASS_ORDER)
        self.assertEqual(self.mod.provider_label("deepinfra"), "DeepInfra")
        self.assertEqual(self.mod._open_net_tokens_field(endpoints["groq"]),
                         "max_completion_tokens")
        self.assertEqual(self.mod._open_net_tokens_field(endpoints["cerebras"]),
                         "max_completion_tokens")
        self.assertEqual(self.mod._open_net_tokens_field(endpoints["together"]),
                         "max_tokens")
        self.assertEqual(
            self.mod._open_net_tokens_field({"id": "custom",
                                             "max_tokens_field": "max_tokens"}),
            "max_tokens")

    def test_vision_chat_is_not_misclassified_as_image_generation(self):
        meta = self._meta({
            "id": "vendor/vision-chat",
            "context_length": 1048576,
            "architecture": {
                "modality": "text+image->text",
                "input_modalities": ["text", "image"],
                "output_modalities": ["text"],
            },
            "supported_parameters": ["tools", "response_format"],
        })
        self.assertEqual(self.mod._open_model_kind("vendor/vision-chat", meta),
                         "chat")
        caps, sources = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["vision"])
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])
        self.assertEqual(sources["vision"], "provider_metadata")

    def test_groq_supported_features_are_authoritative(self):
        # Raw provider metadata without the normalized reported_capabilities
        # field must not raise NameError and must still resolve features.
        caps, _sources = self.mod.open_net_capabilities({
            "supported_features": ["tools", "json_mode"]})
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])

        meta = self._meta({
            "id": "openai/gpt-oss-120b",
            "context_length": 131072,
            "context_window": 131072,
            "max_completion_tokens": 65536,
            "input_modalities": ["text"],
            "output_modalities": ["text"],
            "supported_features": ["tools", "json_mode", "reasoning"],
            "pricing": {"prompt": "0.00000033", "completion": "0.00000071"},
        })
        self.assertEqual(meta["context_length"], 131072)
        self.assertEqual(meta["max_output_tokens"], 65536)
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["prompt"]), 0.33)
        caps, sources = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])
        self.assertFalse(caps["vision"])
        self.assertEqual(sources["tools"], "provider_metadata")
        # A feature list that omits tools is authoritative too.
        meta = self._meta({"id": "x", "supported_features": ["json_mode"]})
        caps, _ = self.mod.open_net_capabilities(meta)
        self.assertFalse(caps["tools"])
        self.assertTrue(caps["json"])

    def test_cerebras_capabilities_limits_and_pricing(self):
        meta = self._meta({
            "id": "gpt-oss-120b",
            "pricing": {"prompt": "0.00000035", "completion": "0.00000075"},
            "capabilities": {
                "streaming": True, "function_calling": True,
                "structured_outputs": True, "vision": False,
                "tools": True, "json_mode": True, "response_format": True,
            },
            "limits": {"max_context_length": 131072,
                       "max_completion_tokens": 40960},
        })
        self.assertEqual(meta["context_length"], 131072)
        self.assertEqual(meta["max_output_tokens"], 40960)
        caps, sources = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])
        self.assertFalse(caps["vision"])
        self.assertTrue(caps["stream"])
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["completion"]),
                               0.75)

    def test_mistral_capabilities_and_context_fields(self):
        meta = self._meta({
            "id": "mistral-large-latest",
            "capabilities": {
                "completion_chat": True, "function_calling": True,
                "vision": True,
            },
            "max_context_length": 131072,
        })
        self.assertEqual(meta["context_length"], 131072)
        caps, _sources = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["vision"])
        self.assertIsNone(caps["json"])
        self.assertEqual(self.mod._open_model_kind("mistral-large-latest", meta),
                         "chat")

    def test_huggingface_provider_metadata_is_aggregated(self):
        meta = self._meta({
            "id": "org/vision-model",
            "architecture": {"input_modalities": ["text", "image"],
                             "output_modalities": ["text"]},
            "providers": [
                {"provider": "a", "status": "live", "context_length": 1048576,
                 "supports_tools": True, "supports_structured_output": True,
                 "max_completion_tokens": 943718,
                 "supported_parameters": ["tools", "response_format"],
                 "pricing": {"input": 0.3, "output": 1.2}},
                {"provider": "b", "status": "live", "context_length": 262144,
                 "supports_tools": True, "supports_structured_output": True,
                 "max_completion_tokens": 65536,
                 "supported_parameters": ["tools", "response_format"],
                 "pricing": {"input": 0.29, "output": 1.2}},
                {"provider": "gone", "status": "down", "context_length": 1,
                 "supports_tools": False, "pricing": {"input": 0,"output": 0}},
            ],
        })
        self.assertEqual(meta["context_length"], 262144)
        self.assertEqual(meta["max_output_tokens"], 65536)
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["prompt"]), 0.29)
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["completion"]), 1.2)
        caps, _ = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])
        self.assertTrue(caps["vision"])

    def test_together_array_catalogue_and_per_million_pricing(self):
        payload = [
            {"id": "org/chat", "type": "chat", "context_length": 131072,
             "pricing": {"input": 0.3, "output": 1.2, "cached_input": 0.03}},
            {"id": "org/bge-large", "type": "embedding",
             "context_length": 512, "pricing": {"input": 0.01}},
        ]
        server = _CatalogServer(payload)
        self.addCleanup(server.close)
        ep = {"id": "together", "base_url": server.base() + "/v1"}
        res = self.mod.probe_open_network(ep, timeout=5)
        self.assertEqual(res["kind"], "ok")
        self.assertEqual(server.last_path, "/v1/models")
        chat = res["model_meta"]["org/chat"]
        self.assertEqual(chat["context_length"], 131072)
        self.assertEqual(self.mod._open_model_kind("org/chat", chat), "chat")
        self.assertAlmostEqual(self.mod._per_mtok(chat["pricing"]["prompt"]), 0.3)
        self.assertAlmostEqual(self.mod._per_mtok(chat["pricing"]["completion"]), 1.2)
        embed = res["model_meta"]["org/bge-large"]
        self.assertEqual(self.mod._open_model_kind("org/bge-large", embed),
                         "embedding")

    def test_deepinfra_metadata_path_discount_and_tags(self):
        payload = {"object": "list", "data": [
            {"id": "vendor/model", "metadata": {
                "context_length": 131072, "max_tokens": 131072,
                "pricing": {"input_tokens": 0.5, "output_tokens": 2.0,
                            "cache_read_tokens": 0.1},
                "discount": 0.4,
                "tags": ["chat", "vlm", "vision", "reasoning"]}},
            {"id": "vendor/embed", "metadata": {
                "context_length": 512,
                "pricing": {"input_tokens": 0.01},
                "tags": ["embed"]}},
            {"id": "vendor/image", "metadata": {
                "pricing": {}, "tags": ["image-gen"]}},
        ]}
        server = _CatalogServer(payload, path="/v1/openai/models?filter=with_meta")
        self.addCleanup(server.close)
        ep = {"id": "deepinfra", "base_url": server.base() + "/v1/openai",
              "models_path": "/v1/openai/models?filter=with_meta",
              "key_env": "DEEPINFRA_API_KEY"}
        res = self.mod.probe_open_network(ep, timeout=5)
        self.assertEqual(res["kind"], "ok")
        self.assertEqual(server.last_path, "/v1/openai/models?filter=with_meta")
        meta = res["model_meta"]["vendor/model"]
        self.assertEqual(meta["context_length"], 131072)
        self.assertIsNone(meta["max_output_tokens"])  # equals context, not a cap
        self.assertEqual(self.mod._open_model_kind("vendor/model", meta), "chat")
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["prompt"]), 0.3)
        self.assertAlmostEqual(self.mod._per_mtok(meta["pricing"]["completion"]), 1.2)
        caps, _ = self.mod.open_net_capabilities(meta)
        self.assertTrue(caps["vision"])
        self.assertIsNone(caps["tools"])
        self.assertEqual(self.mod._open_model_kind(
            "vendor/embed", res["model_meta"]["vendor/embed"]), "embedding")
        self.assertEqual(self.mod._open_model_kind(
            "vendor/image", res["model_meta"]["vendor/image"]), "image")

        os.environ["DEEPINFRA_API_KEY"] = "k"
        self.addCleanup(os.environ.pop, "DEEPINFRA_API_KEY", None)
        reg = {"open_networks": {"endpoints": [ep]}, "open-net": {"models": []}}
        added = self.mod.merge_open_networks(reg, {"deepinfra": res})
        self.assertIn("open:deepinfra:vendor/model", added)
        merged = next(m for m in reg["open-net"]["models"]
                      if m["id"] == "open:deepinfra:vendor/model")
        self.assertEqual(merged["context"], 131072)
        self.assertEqual(merged["pricing"]["in_per_mtok"], 0.3)
        self.assertTrue(merged["capabilities"]["vision"])


class _CopilotStub:
    """Small Copilot API stub: catalog, plan, chat completions, responses."""

    def __init__(self, mode="ok"):
        self.mode = mode
        self.requests = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def _send(self, obj, code=200):
                body = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                if self.path.endswith("/models"):
                    self._send({"data": [
                        {"id": "gpt-4.1", "policy": {"state": "enabled"},
                         "capabilities": {
                             "type": "chat",
                             "limits": {"max_context_window_tokens": 128000,
                                        "max_output_tokens": 16384},
                             "supports": {"tool_calls": True,
                                          "vision": True}},
                         "billing": {"token_prices": {"batch_size": 0}}},
                        {"id": "gpt-5.4-nano", "policy": {"state": "enabled"},
                         "supported_endpoints": ["/responses"],
                         "capabilities": {
                             "type": "chat",
                             "limits": {"max_context_window_tokens": 1050000,
                                        "max_output_tokens": 128000},
                             "supports": {"tool_calls": True}},
                         "billing": {"token_prices": {"batch_size": 0}}},
                        {"id": "text-embedding-3-small",
                         "capabilities": {"type": "embeddings"}},
                        {"id": "disabled-model",
                         "policy": {"state": "disabled"}},
                    ]})
                elif self.path.endswith("/user"):
                    self._send({"access_type_sku": "copilot_individual"})
                else:
                    self._send({}, 404)

            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(n) or b"{}")
                outer.requests.append((self.path, body, dict(self.headers)))
                if self.path.endswith("/chat/completions"):
                    if "max_tokens" in body:
                        self._send({"error": {"message":
                                              "max_tokens is not supported"}}, 400)
                        return
                    self._send({
                        "model": body.get("model"),
                        "choices": [{"message": {"role": "assistant",
                                                  "content": "chat-ok"},
                                     "finish_reason": "stop"}],
                        "usage": {"prompt_tokens": 4, "completion_tokens": 2},
                    })
                elif self.path.endswith("/responses"):
                    if outer.mode == "incomplete":
                        self._send({
                            "status": "incomplete",
                            "incomplete_details": {"reason": "max_output_tokens"},
                            "output": [{"type": "function_call",
                                        "call_id": "call_1",
                                        "name": "read_file",
                                        "arguments": "{\"path\":\"a\"}"}],
                            "usage": {"input_tokens": 5, "output_tokens": 3},
                        })
                    elif outer.mode == "filter":
                        self._send({
                            "status": "incomplete",
                            "incomplete_details": {"reason": "content_filter"},
                            "output": [],
                        })
                    else:
                        self._send({
                            "status": "completed",
                            "output": [{"type": "message", "content": [
                                {"type": "output_text", "text": "resp-ok"}]}],
                            "usage": {"input_tokens": 5, "output_tokens": 3},
                        })
                else:
                    self._send({}, 404)

            def log_message(self, *args):
                pass

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._srv.server_address[1]
        threading.Thread(target=self._srv.serve_forever, daemon=True).start()

    def base(self):
        return "http://127.0.0.1:%d" % self.port

    def close(self):
        self._srv.shutdown()


class CopilotProviderTest(unittest.TestCase):
    """GitHub Copilot is a first-class dispatcher provider: probe/list,
    dispatch, chat completions, and Responses-only models."""

    def setUp(self):
        self.stub = _CopilotStub()
        self.addCleanup(self.stub.close)
        self.tmp = tempfile.mkdtemp(prefix="copilot-provider-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        with open(os.path.join(self.tmp, "registry.json"), "w") as f:
            json.dump({"updated": "2026-12-26"}, f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": ""}, f)

    def run_router(self, *args, env=None):
        full_env = clean_env({
            "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1",
            "COWCAT_AI_ENABLE_OPEN_NET": "0",
            "GH_TOKEN": "test-token",
            "COWCAT_AI_COPILOT_BASE_URL": self.stub.base(),
            "COWCAT_AI_COPILOT_USER_URL": self.stub.base() + "/user",
            "PYTHONDONTWRITEBYTECODE": "1",
        })
        if env:
            full_env.update(env)
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              timeout=60, env=full_env)

    def probe(self):
        p = self.run_router("probe-copilot", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_probe_lists_models_and_connector_row(self):
        result = self.probe()
        self.assertEqual(result["kind"], "ok")
        self.assertEqual(result["models"], 2)  # embedding + disabled filtered
        listed = self.run_router("list", "--provider", "copilot", "--json")
        self.assertEqual(listed.returncode, 0, listed.stderr)
        rows = {r["model"]["id"]: r for r in json.loads(listed.stdout)}
        self.assertIn("copilot:gpt-4.1", rows)
        self.assertIn("copilot:gpt-5.4-nano", rows)
        self.assertEqual(rows["copilot:gpt-4.1"]["class"], "copilot")
        self.assertTrue(rows["copilot:gpt-4.1"]["model"]["capabilities"]["tools"])
        self.assertEqual(rows["copilot:gpt-4.1"]["model"]["context"], 128000)
        self.assertEqual(rows["copilot:gpt-5.4-nano"]["model"]["transport"],
                         "responses")
        status = self.run_router("connector-status", "--json")
        self.assertEqual(status.returncode, 0, status.stderr)
        providers = {p["id"]: p for p in json.loads(status.stdout)["providers"]}
        self.assertIn("copilot", providers)
        self.assertEqual(providers["copilot"]["models"], 2)
        self.assertTrue(providers["copilot"]["available"])

    def test_dispatch_selects_copilot_for_tools(self):
        self.probe()
        p = self.run_router("dispatch", "--task", "use a tool to fetch data",
                            "--needs", "tools", "--policy", "balanced",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        payload = json.loads(p.stdout)
        self.assertEqual(payload["primary"]["provider"], "copilot")
        self.assertEqual(payload["primary"]["transport"]["subcommand"],
                         "openai-call")
        self.assertEqual(payload["primary"]["transport"]["endpoint"],
                         "copilot")
        # Copilot is $0 (included in the plan), not an unpriced WAN model.
        self.assertNotIn("price unknown",
                         payload["primary"].get("rationale") or "")

    def test_openai_call_uses_max_completion_tokens_and_auth_headers(self):
        self.probe()
        p = self.run_router("openai-call", "--model", "copilot:gpt-4.1",
                            "--prompt", "hi", "--max-output-tokens", "50",
                            "--no-thinking", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["reply"], "chat-ok")
        self.assertEqual(out["provider"], "copilot")
        self.assertEqual(out["cost_usd"], 0.0)
        path, body, headers = self.stub.requests[-1]
        self.assertTrue(path.endswith("/chat/completions"))
        self.assertEqual(body.get("max_completion_tokens"), 50)
        self.assertNotIn("max_tokens", body)
        # llama.cpp-only thinking control must not leak to Copilot.
        self.assertNotIn("chat_template_kwargs", body)
        self.assertEqual(headers.get("Authorization"), "Bearer test-token")
        self.assertEqual(headers.get("Copilot-Integration-Id"), "vscode-chat")

    def test_openai_call_routes_responses_only_models(self):
        self.probe()
        p = self.run_router("openai-call", "--model", "copilot:gpt-5.4-nano",
                            "--prompt", "hi", "--max-output-tokens", "40",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["reply"], "resp-ok")
        self.assertEqual(out["tokens_in"], 5)
        self.assertEqual(out["tokens_out"], 3)
        path, body, _headers = self.stub.requests[-1]
        self.assertTrue(path.endswith("/responses"))
        self.assertEqual(body.get("max_output_tokens"), 40)
        self.assertEqual(body.get("store"), False)
        self.assertNotIn("max_tokens", body)
        self.assertEqual(body.get("input")[0]["role"], "user")

    def test_responses_translates_tools_json_and_images(self):
        self.probe()
        body_path = os.path.join(self.tmp, "body.json")
        with open(body_path, "w") as f:
            json.dump({
                "max_tokens": 64,
                "messages": [
                    {"role": "system", "content": "system rules"},
                    {"role": "user", "content": [
                        {"type": "text", "text": "look"},
                        {"type": "image_url", "image_url": {
                            "url": "https://example.invalid/a.png",
                            "detail": "high"}},
                    ]},
                ],
                "tools": [{"type": "function", "function": {
                    "name": "read_file", "description": "Read a file",
                    "parameters": {"type": "object"}}}],
                "tool_choice": "auto",
                "response_format": {"type": "json_schema", "json_schema": {
                    "name": "answer", "strict": True,
                    "schema": {"type": "object"}}},
            }, f)
        p = self.run_router("openai-call", "--model", "copilot:gpt-5.4-nano",
                            "--body-file", body_path, "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        path, body, _headers = self.stub.requests[-1]
        self.assertTrue(path.endswith("/responses"))
        self.assertEqual(body.get("instructions"), "system rules")
        self.assertEqual(body.get("max_output_tokens"), 64)
        content = body["input"][0]["content"]
        self.assertEqual(content[0], {"type": "input_text", "text": "look"})
        self.assertEqual(content[1], {"type": "input_image",
                                     "image_url": "https://example.invalid/a.png",
                                     "detail": "high"})
        self.assertEqual(body["tools"][0], {
            "type": "function", "name": "read_file",
            "description": "Read a file", "parameters": {"type": "object"}})
        self.assertEqual(body.get("tool_choice"), "auto")
        self.assertEqual(body.get("text"), {"format": {
            "type": "json_schema", "name": "answer",
            "schema": {"type": "object"}, "strict": True}})

    def test_responses_incomplete_is_truncated_and_filter_errors(self):
        with self._probe_mode("incomplete"):
            p = self.run_router("openai-call", "--model", "copilot:gpt-5.4-nano",
                                "--prompt", "hi", "--json")
            self.assertEqual(p.returncode, 0, p.stderr)
            out = json.loads(p.stdout)
            self.assertTrue(out["truncated"])
            self.assertEqual(out["finish_reason"], "length")
            self.assertEqual(out["tool_calls"][0]["function"]["name"],
                             "read_file")
        self.stub.mode = "filter"
        p = self.run_router("openai-call", "--model", "copilot:gpt-5.4-nano",
                            "--prompt", "hi", "--json")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("provider_error", p.stderr)

    def _probe_mode(self, mode):
        stub = _CopilotStub(mode=mode)
        self.addCleanup(stub.close)
        self.stub = stub
        self.probe()
        return self._noop()

    class _noop:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False


class _TruncatingChatStub:
    """OpenAI-compatible chat stub: first reply is empty+truncated, then ok."""

    def __init__(self):
        self.requests = []
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length", 0))
                body = json.loads(self.rfile.read(n) or b"{}")
                outer.requests.append(body)
                if len(outer.requests) == 1:
                    msg = {"role": "assistant", "content": ""}
                    finish = "length"
                else:
                    msg = {"role": "assistant", "content": "ok"}
                    finish = "stop"
                data = json.dumps({
                    "choices": [{"message": msg, "finish_reason": finish}],
                    "usage": {"prompt_tokens": 2, "completion_tokens": 1},
                }).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self._srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._srv.server_address[1]
        threading.Thread(target=self._srv.serve_forever, daemon=True).start()

    def close(self):
        self._srv.shutdown()


class OpenNetTokenCapTest(unittest.TestCase):
    """Groq/Cerebras reject max_tokens; the truncation retry must use
    max_completion_tokens and must never widen a caller-supplied cap."""

    def setUp(self):
        self.stub = _TruncatingChatStub()
        self.addCleanup(self.stub.close)
        self.tmp = tempfile.mkdtemp(prefix="open-net-cap-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.router = os.path.join(self.tmp, "router.py")
        shutil.copy(os.path.join(ROOT, "router.py"), self.router)
        reg = {"open_networks": {"endpoints": [{
            "id": "groq", "name": "Groq", "key_env": "OPEN_NET_TEST_KEY",
            "base_url": "http://127.0.0.1:%d/v1" % self.stub.port}]},
            "open-net": {"models": [{
                "id": "open:groq:test-model",
                "name": "open:groq:test-model",
                "api_model": "test-model", "endpoint": "groq",
                "family": "open-net", "tier": "free", "kind": "chat"}]}}
        with open(os.path.join(self.tmp, "registry.json"), "w") as f:
            json.dump(reg, f)
        with open(os.path.join(self.tmp, "config.json"), "w") as f:
            json.dump({"api_key": ""}, f)

    def run_router(self, *args):
        env = clean_env({
            "COWCAT_AI_LOCAL_INVENTORY_FIXTURE": "1",
            "COWCAT_AI_ENABLE_OPEN_NET": "1",
            "OPEN_NET_TEST_KEY": "k",
            "PYTHONDONTWRITEBYTECODE": "1",
        })
        return subprocess.run([sys.executable, self.router] + list(args),
                              cwd=self.tmp, capture_output=True, text=True,
                              timeout=60, env=env)

    def test_retry_uses_max_completion_tokens_when_none_was_set(self):
        p = self.run_router("openai-call", "--model", "open:groq:test-model",
                            "--prompt", "hi", "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(json.loads(p.stdout)["reply"], "ok")
        self.assertEqual(len(self.stub.requests), 2)
        for body in self.stub.requests:
            self.assertNotIn("max_tokens", body)
        self.assertEqual(self.stub.requests[1].get("max_completion_tokens"),
                         512)

    def test_thinking_budget_never_sends_llama_cpp_field_to_wan(self):
        p = self.run_router("openai-call", "--model", "open:groq:test-model",
                            "--prompt", "hi", "--thinking-budget", "0",
                            "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        for body in self.stub.requests:
            self.assertNotIn("chat_template_kwargs", body)

    def test_body_file_cap_is_locked_under_any_cap_key(self):
        body_path = os.path.join(self.tmp, "body.json")
        with open(body_path, "w") as f:
            json.dump({"max_completion_tokens": 30,
                       "messages": [{"role": "user", "content": "hi"}]}, f)
        p = self.run_router("openai-call", "--model", "open:groq:test-model",
                            "--body-file", body_path, "--json")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(len(self.stub.requests), 1)
        self.assertEqual(self.stub.requests[0].get("max_completion_tokens"), 30)
        self.assertNotIn("max_tokens", self.stub.requests[0])

    def test_body_file_llama_cpp_field_never_reaches_wan(self):
        body_path = os.path.join(self.tmp, "body.json")
        with open(body_path, "w") as f:
            json.dump({"chat_template_kwargs": {"enable_thinking": False},
                       "messages": [{"role": "user", "content": "hi"}]}, f)
        p = self.run_router("openai-call", "--model", "open:groq:test-model",
                            "--body-file", body_path, "--json")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(self.stub.requests)
        for body in self.stub.requests:
            self.assertNotIn("chat_template_kwargs", body)


class SharedProviderContractTest(unittest.TestCase):
    """Dispatcher/provider_contracts.json is the shared Python/Swift source."""

    @classmethod
    def setUpClass(cls):
        cls.mod = load_router()
        with open(os.path.join(ROOT, "provider_contracts.json"),
                  encoding="utf-8") as fh:
            cls.contract = json.load(fh)

    def test_json_matches_embedded_fallback(self):
        embedded = self.mod._EMBEDDED_PROVIDER_CONTRACTS
        for key, value in embedded.items():
            self.assertEqual(self.contract.get(key), value, key)

    def test_contract_values_drive_dispatcher_helpers(self):
        mod = self.mod
        for reason in self.contract["truncated_finish_reasons"]:
            self.assertTrue(mod.finish_is_truncated(reason), reason)
            self.assertTrue(mod.finish_is_truncated(reason.upper()), reason)
        self.assertFalse(mod.finish_is_truncated("stop"))
        for provider in self.contract["thinking_kwargs_providers"]:
            self.assertTrue(mod.thinking_kwargs_supported(provider), provider)
        for provider in ("open-net", "copilot", "gemini"):
            self.assertFalse(mod.thinking_kwargs_supported(provider), provider)
        for endpoint_id in self.contract["open_net"]["max_completion_tokens_endpoints"]:
            self.assertEqual(mod._open_net_tokens_field({"id": endpoint_id}),
                             "max_completion_tokens")
        self.assertEqual(mod._open_net_tokens_field({"id": "openrouter"}),
                         "max_tokens")

    def test_copilot_max_completion_tokens_policies(self):
        mod = self.mod
        for model in ("gpt-4.1", "o1-preview", "o3-mini", "o4-mini",
                      "openai/gpt-5", "vendor/o3-high"):
            self.assertTrue(mod._copilot_uses_max_completion_tokens(model), model)
        for model in ("claude-haiku-4.5", "gemini-2.5-pro", "qwen3-coder"):
            self.assertFalse(mod._copilot_uses_max_completion_tokens(model), model)

    def test_open_net_feature_keys_detected(self):
        tool_key = self.contract["open_net"]["tool_feature_keys"][0]
        json_key = self.contract["open_net"]["json_feature_keys"][0]
        caps, _ = self.mod.open_net_capabilities({
            "supported_parameters": [],
            "supported_features": [tool_key, json_key],
        })
        self.assertTrue(caps["tools"])
        self.assertTrue(caps["json"])

    def test_missing_json_falls_back_to_embedded(self):
        tmp = tempfile.mkdtemp(prefix="contracts-fallback-")
        self.addCleanup(shutil.rmtree, tmp, True)
        for name in ("router.py", "registry.json"):
            shutil.copy(os.path.join(ROOT, name), os.path.join(tmp, name))
        spec = importlib.util.spec_from_file_location(
            "router_contracts_fixture_%d" % os.getpid(),
            os.path.join(tmp, "router.py"))
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        self.assertEqual(mod.PROVIDER_CONTRACTS["schema"], 1)
        self.assertIn("length", mod._TRUNCATED_FINISH_REASONS)
        self.assertTrue(mod.thinking_kwargs_supported("llamaswap"))


class AuthenticatedHTTPTest(unittest.TestCase):
    """Every key-bearing HTTP path goes through the shared no-redirect opener."""

    def setUp(self):
        self.mod = load_router()

    def test_http_open_uses_module_opener_at_call_time(self):
        calls = []

        class FakeOpener:
            def open(self, req, timeout=None):
                calls.append((req, timeout))
                return "sentinel"

        original = self.mod._NO_REDIRECT_OPENER
        self.mod._NO_REDIRECT_OPENER = FakeOpener()
        self.addCleanup(setattr, self.mod, "_NO_REDIRECT_OPENER", original)
        self.assertEqual(self.mod._http_open("http://127.0.0.1/x", 3),
                         "sentinel")
        self.assertEqual(calls[0][0], "http://127.0.0.1/x")
        self.assertEqual(calls[0][1], 3)

    def test_redirect_refused_and_key_never_forwarded(self):
        seen = []

        class Target(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()

            def log_message(self, *args):
                pass

        target = http.server.HTTPServer(("127.0.0.1", 0), Target)
        target_port = target.server_address[1]

        class Redirect(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(302)
                self.send_header("Location",
                                 "http://127.0.0.1:%d/v1/models" % target_port)
                self.end_headers()

            def log_message(self, *args):
                pass

        redirect = http.server.HTTPServer(("127.0.0.1", 0), Redirect)
        port = redirect.server_address[1]
        t1 = threading.Thread(target=target.serve_forever, daemon=True)
        t2 = threading.Thread(target=redirect.serve_forever, daemon=True)
        t1.start()
        t2.start()
        try:
            req = urllib.request.Request(
                "http://127.0.0.1:%d/v1/models" % port,
                headers={"Authorization": "Bearer secret"})
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                self.mod._http_open(req, 2)
        finally:
            redirect.shutdown()
            target.shutdown()
            redirect.server_close()
            target.server_close()
        self.assertIn(ctx.exception.code, (301, 302, 303, 307, 308))
        self.assertEqual(seen, [], "redirect must not forward the key")


if __name__ == "__main__":
    unittest.main()
