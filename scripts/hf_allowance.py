#!/usr/bin/env python3
"""Hugging Face allowance + usage tracker.

Hugging Face does not publish a token or request cap for Inference Providers:
the allowance is **monthly compute credits** ($2.00 for PRO, $0 for free; pay as
you go beyond). Source: https://huggingface.co/docs/inference-providers/pricing
So this tracker reports the credit window from `whoami-v2`, then the tokens and
requests this machine actually spent, and appends one snapshot per run so the
trend is visible on disk.

Caveat it will not hide: the dispatcher's ledger buckets every open-network
provider under the `open-net` family, so the request/token counts here are a
*pool* shared with OpenRouter, Groq, NVIDIA and friends — not HF alone. Calls
made outside the dispatcher (a direct curl, a notebook) never reach the ledger
at all; Hugging Face's own billing page is the only exact spend figure:
https://huggingface.co/settings/billing

The token is read from the dispatcher keystore and never printed.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
import urllib.error
import urllib.request

KEYSTORE = os.path.expanduser("~/.cowcat.ai/dispatcher/config.json")


def load_token() -> str:
    env = os.environ.get("HF_TOKEN", "").strip()
    if env:
        return env
    try:
        with open(KEYSTORE) as fh:
            cfg = json.load(fh)
        tok = ((cfg.get("open_net_keys") or {}).get("huggingface") or "").strip()
    except (OSError, ValueError) as exc:
        sys.exit(f"keystore unreadable: {exc}")
    if not tok:
        sys.exit("no Hugging Face key in the keystore (open_net_keys.huggingface)")
    return tok


def account(token: str) -> dict:
    req = urllib.request.Request(
        "https://huggingface.co/api/whoami-v2",
        headers={"Authorization": f"Bearer {token}",
                 "User-Agent": "cowcat.ai-allowance/1"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            data = json.load(resp)
    except urllib.error.HTTPError as exc:
        sys.exit(f"whoami failed: HTTP {exc.code}")
    except OSError as exc:
        sys.exit(f"whoami failed: {exc}")
    return data


def dispatcher_usage(days: int) -> dict:
    path = os.path.expanduser("~/.cowcat.ai/dispatcher/state/usage.json")
    try:
        with open(path) as fh:
            ledger = json.load(fh)
    except (OSError, ValueError):
        return {"requests": 0, "in": 0, "out": 0, "day_count": 0}
    today = dt.date.today()
    floor = today - dt.timedelta(days=days - 1)
    req = tokens_in = tokens_out = seen = 0
    for day, bucket in (ledger.get("days") or {}).items():
        try:
            when = dt.date.fromisoformat(day)
        except ValueError:
            continue
        if when < floor:
            continue
        seen += 1
        fam = (bucket.get("families") or {}).get("open-net") or {}
        req += int(fam.get("requests") or 0)
        tokens_in += int(fam.get("input_tokens") or 0)
        tokens_out += int(fam.get("output_tokens") or 0)
    return {"requests": req, "in": tokens_in, "out": tokens_out, "day_count": seen}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=31,
                    help="window to sum from the dispatcher ledger (default 31)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--no-record", action="store_true",
                    help="print only; do not append a snapshot")
    args = ap.parse_args()

    who = account(load_token())
    period_end = who.get("periodEnd")
    period = (dt.datetime.fromtimestamp(period_end, dt.timezone.utc).date().isoformat()
              if isinstance(period_end, (int, float)) else None)
    pro = bool(who.get("isPro"))
    credits = 2.00 if pro else 0.00
    usage = dispatcher_usage(args.days)
    snapshot = {
        "at": dt.datetime.now().astimezone().isoformat(timespec="seconds"),
        "account": who.get("name"),
        "plan": "pro" if pro else "free",
        "credit_usd": credits,
        "period_end": period,
        "can_pay_as_you_go": bool(who.get("canPay")),
        "window_days": args.days,
        "open_net_requests": usage["requests"],
        "open_net_tokens_in": usage["in"],
        "open_net_tokens_out": usage["out"],
        "ledger_days_present": usage["day_count"],
    }

    if not args.no_record:
        history_path = os.path.expanduser(
            "~/.cowcat.ai/dispatcher/state/hf_allowance.json")
        try:
            with open(history_path) as fh:
                history = json.load(fh)
        except (OSError, ValueError):
            history = {"version": 1, "snapshots": []}
        history.setdefault("snapshots", []).append(snapshot)
        history["snapshots"] = history["snapshots"][-200:]
        tmp = history_path + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(history, fh, indent=1)
        os.chmod(tmp, 0o600)
        os.replace(tmp, history_path)

    if args.json:
        print(json.dumps(snapshot, indent=1))
        return

    print(f"Hugging Face — account {snapshot['account']} ({snapshot['plan']})")
    print(f"  allowance        ${credits:.2f} of compute credits per month"
          + ("" if pro else "  (free tier: buy credits or upgrade to PRO)"))
    print(f"  period ends      {period or 'unknown'}")
    print(f"  pay-as-you-go    {'enabled' if snapshot['can_pay_as_you_go'] else 'off'}")
    print(f"  dispatcher use   {usage['requests']} requests, "
          f"{usage['in']}+{usage['out']} tokens over {args.days}d "
          f"({usage['day_count']} day(s) on record)")
    print("  note             counts are the shared open-net pool; HF spend is "
          "exact only at huggingface.co/settings/billing")
    if not args.no_record:
        print("  tracked          ~/.cowcat.ai/dispatcher/state/hf_allowance.json")


if __name__ == "__main__":
    main()
