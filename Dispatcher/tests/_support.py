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
    """
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(INHERITED_PREFIXES)
           or any(key.startswith(prefix) for prefix in keep)}
    env.update(extra or {})
    return env
