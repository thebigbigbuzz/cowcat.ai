"""Shared helpers for the dispatcher tests.

A developer shell that has run the app (or a dispatcher command) exports
`MODEL_ROUTER_*` and `COWCAT_AI_*` into the environment. Those change routing,
sensitivity and workspace labels, so a test that inherits them can pass or fail
depending on what the machine was doing earlier. Every subprocess the tests
spawn starts from `clean_env()` instead.
"""
import os

INHERITED_PREFIXES = ("MODEL_ROUTER_", "COWCAT_AI_")


def clean_env(extra=None, keep=()):
    """The current environment minus inherited dispatcher state, plus `extra`.

    `keep` lists variable-name prefixes that survive the scrub, for the rare
    test that deliberately exercises inherited state.

    Local-model wake is off by default: CLI paths may call `wake_local()`, and
    pointing it at a stub server makes it try to start the real LM Studio
    server and poll for 1.5s. Tests that exercise waking pass
    `COWCAT_AI_WAKE_LOCAL_MODELS=1` explicitly.
    """
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(INHERITED_PREFIXES)
           or any(key.startswith(prefix) for prefix in keep)}
    env.setdefault("COWCAT_AI_WAKE_LOCAL_MODELS", "0")
    env.update(extra or {})
    return env


def scrub_process_env(keep=()):
    """Remove inherited dispatcher state from this test process.

    In-process router loads (fresh_router helpers) read os.environ directly,
    so a developer shell that ran the app would otherwise change their result.
    """
    for key in list(os.environ):
        if key.startswith(INHERITED_PREFIXES) \
                and not any(key.startswith(prefix) for prefix in keep):
            os.environ.pop(key, None)
    return os.environ
