#!/usr/bin/env python3
"""Watch the cowcat.ai app while it runs on LAN models.

Every 10 s: confirm the app and peers watcher are alive, confirm every
configured llama-swap LAN endpoint answers, and check the app's AppleEvent
responsiveness. Restarts the app on crash or confirmed hang; restarts the
peers watcher if it dies; logs LAN endpoint failures and recoveries. Reports
the dispatcher queue runner and pending queue depth in the status file (the
app owns the runner: a detached runner loses macOS Local Network permission,
so this script only reports a missing runner, never starts one).

Stop with: touch ~/Library/Logs/cowcat.ai/watchdog.stop
Check    : python3 scripts/watchdog.py --status   (flags a stale heartbeat)
Duration : COWCAT_WATCH_HOURS (default 6; 0 = run until stopped)

The status file records its own state ("running" / "stopped" / "exited") and
every exit path is logged, so a killed watchdog is distinguishable from a
finished one. scripts/install_watchdog.sh installs an optional LaunchAgent
that keeps the watchdog (and therefore the app) alive permanently.
"""
import argparse
import fcntl
import json
import os
import pathlib
import signal
import subprocess
import sys
import time
from datetime import datetime

APP = "/Applications/cowcat.ai.app"
BIN = APP + "/Contents/MacOS/cowcat.ai"
ROUTER = APP + "/Contents/Resources/Dispatcher/router.py"
PYTHON = APP + "/Contents/Resources/python/bin/python3"
LOG_DIR = pathlib.Path.home() / "Library/Logs/cowcat.ai"
LOG = LOG_DIR / "watchdog.log"
STOP = LOG_DIR / "watchdog.stop"
STATUS = LOG_DIR / "watchdog-status.json"
CONFIG = pathlib.Path.home() / ".cowcat.ai/dispatcher/config.json"
QUEUE_DIR = pathlib.Path.home() / ".cowcat.ai/dispatcher/state/queue"
QUEUE_LOCK = QUEUE_DIR / "runner.lock"
QUEUE_JOBS = QUEUE_DIR / "jobs"
DURATION = int(os.environ.get("COWCAT_WATCH_HOURS", "6")) * 3600
INTERVAL = 10
STALE_SECONDS = INTERVAL * 3

_state = {"stop_reason": None}


def log(msg):
    stamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"{stamp} {msg}"
    print(line, flush=True)
    try:
        if LOG.exists() and LOG.stat().st_size > 5_000_000:
            LOG.write_text(LOG.read_text()[-1_000_000:])
        with LOG.open("a") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def run(cmd, timeout=15, env=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(cmd, 124, "", "timeout")


def app_pids():
    r = run(["pgrep", "-f", BIN])
    return [int(x) for x in r.stdout.split() if x.isdigit()]


def watch_pids():
    r = run(["pgrep", "-f", "Dispatcher/router.py peers watch"])
    return [int(x) for x in r.stdout.split() if x.isdigit()]


def openai_pids():
    r = run(["pgrep", "-f", "Dispatcher/router.py openai-call"])
    return [int(x) for x in r.stdout.split() if x.isdigit()]


def load_servers():
    try:
        cfg = json.loads(CONFIG.read_text())
        return [(s["id"], s["base_url"].rstrip("/"),
                 cfg.get("llamaswap_keys", {}).get(s["id"], ""))
                for s in cfg["llamaswap"]["servers"]]
    except Exception:
        return []


def model_check(server_id, base, key):
    r = run(["curl", "-sS", "-m", "8", "-o", "/dev/null", "-w", "%{http_code}",
             "-H", "Authorization: Bearer " + key, base + "/v1/models"])
    code = r.stdout.strip()
    if code == "200":
        return ("ok", "http 200")
    return ("fail", f"http {code or '000'} {r.stderr.strip()[:120]}")


def responsive():
    r = run(["perl", "-e", "alarm 6; exec @ARGV", "osascript", "-e",
             'tell application "cowcat.ai" to get version'], timeout=10)
    return r.returncode == 0 and bool(r.stdout.strip())


def queue_runner_alive():
    """The runner holds an exclusive flock on runner.lock while it lives."""
    try:
        QUEUE_DIR.mkdir(parents=True, exist_ok=True)
        fd = os.open(str(QUEUE_LOCK), os.O_CREAT | os.O_RDWR, 0o600)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False
        except BlockingIOError:
            return True
    finally:
        os.close(fd)


def queue_pending():
    """Count live (queued + running) jobs. Cheap: a handful of job files."""
    counts = {"queued": 0, "running": 0}
    try:
        names = os.listdir(QUEUE_JOBS)
    except OSError:
        return counts
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(QUEUE_JOBS, name)) as fh:
                status = json.load(fh).get("status")
        except (OSError, ValueError):
            continue
        if status in counts:
            counts[status] += 1
    return counts


def launch_app():
    log("ACTION restarting cowcat.ai app")
    run(["open", "-a", APP], timeout=15)
    time.sleep(6)


def launch_watcher():
    log("ACTION starting peers watcher")
    env = dict(os.environ, MODEL_ROUTER_WORKSPACE="cowcat.ai")
    try:
        subprocess.Popen([PYTHON, "-B", ROUTER, "peers", "watch"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         stdin=subprocess.DEVNULL, env=env, start_new_session=True)
    except OSError as exc:
        log(f"watcher start failed: {exc}")


def write_status(state, started, **extra):
    status = {
        "updated": datetime.now().isoformat(timespec="seconds"),
        "state": state,
        "pid": os.getpid(),
        "started": datetime.fromtimestamp(started).isoformat(timespec="seconds"),
        "interval_s": INTERVAL,
        "duration_s": DURATION if DURATION else None,
    }
    status.update(extra)
    try:
        STATUS.parent.mkdir(parents=True, exist_ok=True)
        STATUS.write_text(json.dumps(status, indent=1))
    except OSError:
        pass


def cmd_status(_args=None):
    """Print the watchdog status and flag a stale heartbeat.

    Exit codes: 0 running, 1 not running / never ran, 2 stale heartbeat.
    """
    try:
        status = json.loads(STATUS.read_text())
    except (OSError, ValueError):
        print(json.dumps({"state": "missing", "status_file": str(STATUS)}, indent=1))
        print("watchdog: never ran or status file removed")
        return 1
    stale_for = None
    try:
        updated = datetime.fromisoformat(status.get("updated", ""))
        stale_for = (datetime.now() - updated).total_seconds()
    except (TypeError, ValueError):
        pass
    pid = status.get("pid")
    alive = False
    if pid:
        try:
            os.kill(int(pid), 0)
            alive = True
        except OSError:
            alive = False
    stale = (status.get("state") == "running"
             and (stale_for is None or stale_for > STALE_SECONDS))
    view = dict(status, pid_alive=alive, stale=stale,
                heartbeat_age_s=None if stale_for is None else round(stale_for))
    print(json.dumps(view, indent=1))
    if stale:
        print("watchdog: STALE - state says running but the heartbeat is "
              f"{round(stale_for)}s old (killed without cleanup?)")
        return 2
    if status.get("state") == "running" and alive:
        print("watchdog: running")
        return 0
    print(f"watchdog: not running (state={status.get('state')})")
    return 1


def _install_stop_handlers():
    def _handler(signum, _frame):
        _state["stop_reason"] = signal.Signals(signum).name
        raise SystemExit(0)

    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        try:
            signal.signal(sig, _handler)
        except (ValueError, OSError):
            pass


def main():
    if len(sys.argv) > 1 and sys.argv[1] in ("--status", "-s"):
        parser = argparse.ArgumentParser(prog="watchdog.py")
        parser.add_argument("--status", "-s", action="store_true")
        return cmd_status(parser.parse_args())
    started = time.time()
    _install_stop_handlers()
    if STOP.exists():
        STOP.unlink()
    servers = load_servers()
    log(f"watchdog started (pid {os.getpid()}, duration "
        f"{DURATION // 3600 if DURATION else 'unlimited'}h, interval {INTERVAL}s, "
        f"servers={[s[0] for s in servers]})")
    hang_strikes = 0
    restarts = 0
    watcher_starts = 0
    last_app_pid = None
    runner_strikes = 0
    runner_alerted = False
    exit_state = "exited"
    mstate = {sid: "unknown" for sid, _, _ in servers}
    mstrikes = {sid: 0 for sid, _, _ in servers}
    snapshot = {}
    try:
        while DURATION == 0 or time.time() - started < DURATION:
            if STOP.exists():
                _state["stop_reason"] = "stop file"
                log("watchdog stopped by stop file")
                exit_state = "stopped"
                break
            pids = app_pids()
            wpids = watch_pids()
            opids = openai_pids()

            if not pids:
                log("FAIL cowcat.ai app is not running")
                launch_app()
                restarts += 1
                pids = app_pids()
                if not pids:
                    log("FAIL relaunch did not produce a process")
            elif pids[0] != last_app_pid:
                last_app_pid = pids[0]
                log(f"OK app pid {pids[0]}")
                hang_strikes = 0

            if pids:
                if responsive():
                    hang_strikes = 0
                else:
                    hang_strikes += 1
                    log(f"WARN app did not answer AppleEvent (strike {hang_strikes}/2)")
                    if hang_strikes >= 2:
                        log(f"FAIL app unresponsive; restarting pid {pids[0]}")
                        run(["kill", "-TERM", str(pids[0])], timeout=5)
                        time.sleep(3)
                        if app_pids():
                            run(["kill", "-KILL", str(pids[0])], timeout=5)
                        launch_app()
                        restarts += 1
                        hang_strikes = 0
                        last_app_pid = None
                        pids = app_pids()

            if pids and not wpids:
                log("FAIL peers watcher not running")
                launch_watcher()
                watcher_starts += 1
                time.sleep(2)
                wpids = watch_pids()

            # The queue runner is owned by the app (a detached runner loses
            # macOS Local Network permission). Report, never spawn.
            runner_alive = queue_runner_alive()
            pending = queue_pending()
            if pending["queued"] > 0 and not runner_alive:
                runner_strikes += 1
                if not runner_alerted:
                    log(f"WARN queue runner not running with {pending['queued']} "
                        f"queued job(s) (strike {runner_strikes})")
                    if runner_strikes >= 3:
                        log("ALERT queue runner missing for 30s; queued jobs "
                            "cannot run until the app starts it (app is "
                            + ("running" if pids else "not running") + ")")
                        runner_alerted = True
            else:
                if runner_alerted:
                    log("OK queue runner healthy")
                runner_strikes = 0
                runner_alerted = False

            for sid, base, key in servers:
                state, detail = model_check(sid, base, key)
                if state == "ok":
                    if mstate[sid] != "ok":
                        log(f"OK LAN model endpoint {sid} reachable ({base})")
                    mstate[sid] = "ok"
                    mstrikes[sid] = 0
                else:
                    mstrikes[sid] += 1
                    if mstate[sid] != "fail" or mstrikes[sid] in (1, 3) or mstrikes[sid] % 6 == 0:
                        log(f"WARN LAN model endpoint {sid} {detail} (strike {mstrikes[sid]})")
                    if mstrikes[sid] == 3:
                        log(f"ALERT LAN model endpoint {sid} failing for 30s; continuing to retry")
                    mstate[sid] = "fail"

            snapshot = dict(
                app_pids=pids, watch_pids=wpids, openai_pids=opids,
                queue_runner_alive=runner_alive, queue_pending=pending,
                models={sid: {"state": mstate[sid], "strikes": mstrikes[sid]}
                        for sid, _, _ in servers},
                hang_strikes=hang_strikes, restarts=restarts,
                watcher_starts=watcher_starts)
            write_status("running", started, **snapshot)
            time.sleep(INTERVAL)
        else:
            log("watchdog finished its configured duration")
    finally:
        reason = _state["stop_reason"]
        final_state = "stopped" if reason else exit_state
        write_status(final_state, started, stop_reason=reason, **snapshot)
        log("watchdog exiting" if reason is None
            else f"watchdog exiting ({reason})")
    return 0


if __name__ == "__main__":
    sys.exit(main() or 0)
