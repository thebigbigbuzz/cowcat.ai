"""GitHub Copilot authorization: a hosted family with a dynamic model catalog.

The app asks for a lease under family "copilot" before a Copilot turn when
dispatcher routing is on. Copilot models are fetched live from the API (per
GitHub account), so none of them exist in the static registry; authorize must
still grant the lease under the hosted bounds, while every other unknown model
keeps failing closed.
"""
import json

from _router_support import _Harness


class CopilotAuthorizeTest(_Harness):
    def test_copilot_family_leases_dynamic_model(self):
        proc = self.run_router("authorize", "--family", "copilot",
                               "--model", "gpt-4.1", "--tokens", "120",
                               "--json")
        self.assertEqual(proc.returncode, 0, proc.stderr[:400])
        payload = json.loads(proc.stdout)
        self.assertTrue(payload.get("ok"))
        self.assertTrue(payload.get("lease"))
        self.assertEqual(payload.get("family"), "copilot")
        self.assertEqual(payload.get("model"), "gpt-4.1")

    def test_unknown_model_still_fails_closed_for_other_families(self):
        proc = self.run_router("authorize", "--family", "lmstudio-local",
                               "--model", "definitely-not-a-model",
                               "--json")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("unknown_model", proc.stderr)

    def test_unknown_model_fails_closed_with_default_family(self):
        proc = self.run_router("authorize", "--model", "gpt-4.1", "--json")
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("unknown_model", proc.stderr)


if __name__ == "__main__":
    import unittest
    unittest.main()
