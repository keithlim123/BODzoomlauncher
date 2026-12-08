#!/usr/bin/env python3
"""User-session Zoom launcher. Unverified settings always block dispatch."""
import argparse
import fcntl
import hashlib
import json
import logging
from logging.handlers import RotatingFileHandler
import os
from datetime import datetime, timedelta
from pathlib import Path
import plistlib
import re
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qs, urlencode, urlsplit, urlunsplit
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parent
LOGS = ROOT / "logs"
LABEL = "com.keith.autozoom"
HELPER = ROOT / "Auto Zoom Privacy Verifier.app/Contents/MacOS/zoom_accessibility"
ZONE = ZoneInfo("Asia/Taipei")
BUNDLE = "us.zoom.xos"


def now():
    return datetime.now(ZONE)


def command(*args, timeout=10):
    return subprocess.run(args, text=True, capture_output=True, timeout=timeout)


def check(*args, timeout=10):
    result = command(*args, timeout=timeout)
    if result.returncode:
        raise RuntimeError(result.stdout.strip() or result.stderr.strip() or "macOS command failed")
    return result.stdout.strip()


def load_config():
    config = json.loads((ROOT / "config.json").read_text())
    url = urlsplit(config["meeting_url"])
    if (url.scheme != "https" or not url.hostname or
            not (url.hostname == "zoom.us" or url.hostname.endswith(".zoom.us")) or
            url.netloc != url.hostname or not re.fullmatch(r"/j/[0-9]{9,11}/?", url.path)):
        raise ValueError("Expected a Zoom HTTPS meeting link.")
    parameters = parse_qs(url.query, strict_parsing=True) if url.query else {}
    if parameters.keys() - {"pwd"} or any(len(v) != 1 for v in parameters.values()):
        raise ValueError("The meeting URL supports only a single invite passcode token.")
    if (config["timezone"], config["hour"], config["minute"]) != ("Asia/Taipei", 0, 0):
        raise ValueError("Schedule must match the LaunchAgent: midnight, Asia/Taipei.")
    if type(config["window_minutes"]) is not int or not 1 <= config["window_minutes"] <= 30:
        raise ValueError("window_minutes must be an integer from 1 through 30.")
    if config["transport"] not in ("native", "https"):
        raise ValueError("transport must be native or https.")
    return config, url, parameters


def inside_window(config, instant):
    instant = instant.astimezone(ZONE)
    midnight = instant.replace(hour=0, minute=0, second=0, microsecond=0)
    return instant < midnight + timedelta(minutes=config["window_minutes"] + 1)


def mac_timezone():
    return os.readlink("/etc/localtime").split("/zoneinfo/")[-1]


def find_zoom():
    matches = command("/usr/bin/mdfind", 'kMDItemCFBundleIdentifier == "us.zoom.xos"')
    candidates = [Path(item) for item in matches.stdout.splitlines()]
    candidates.extend([Path("/Applications/zoom.us.app"), Path.home() / "Applications/zoom.us.app"])
    for app in dict.fromkeys(candidates):
        try:
            with (app / "Contents/Info.plist").open("rb") as file:
                info = plistlib.load(file)
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if info.get("CFBundleIdentifier") == BUNDLE:
            return app, info
    raise RuntimeError("Zoom Workplace was not found.")


def join_url(url, parameters, use_native):
    if use_native:
        query = {"action": "join", "confno": url.path.strip("/").split("/")[-1]}
        if "pwd" in parameters:
            query["pwd"] = parameters["pwd"][0]
        return urlunsplit(("zoommtg", url.netloc, "/join", urlencode(query), ""))
    return urlunsplit(("https", url.netloc, url.path, url.query, ""))


def native_handler(info):
    return any("zoommtg" in item.get("CFBundleURLSchemes", [])
               for item in info.get("CFBundleURLTypes", []))


def verify_zoom(mode):
    if not HELPER.is_file():
        raise RuntimeError("Build the Accessibility verifier with ./test.sh --build.")
    # Launch the bundle so macOS attributes Accessibility to the verifier app.
    with tempfile.TemporaryDirectory(prefix="verifier-", dir=LOGS) as folder:
        result = Path(folder) / "result.txt"
        command("/usr/bin/open", "-g", "-n", "-W", "-a", str(HELPER.parents[2]),
                "--args", mode, str(result), timeout=32)
        if not result.is_file():
            raise RuntimeError("The verifier app did not return a result in this graphical session.")
        status, message = result.read_text().split("\n", 1)
        if status != "ok":
            raise RuntimeError(message)
        return message


def online(host, can_continue):
    for attempt, delay in enumerate((0, 5, 15, 30), start=1):
        if delay:
            time.sleep(delay)
        if not can_continue():
            return False
        try:
            with socket.create_connection((host, 443), timeout=5):
                return True
        except OSError:
            logging.warning("Zoom network preflight failed (%d/4).", attempt)
    return False


def read_json(path):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return {}


def write_json(path, value):
    temporary = path.with_suffix(".new")
    with temporary.open("w") as file:
        json.dump(value, file)
        file.flush()
        os.fsync(file.fileno())
    temporary.replace(path)


def signature(app, info):
    return {
        "project": hashlib.sha256((ROOT / "config.json").read_bytes() + HELPER.read_bytes() +
                                  Path(__file__).read_bytes()).hexdigest(),
        "app": str(app),
        "zoom_build": info.get("CFBundleVersion"),
    }


def validation_current(app, info):
    if not HELPER.is_file():
        return False
    validation = read_json(LOGS / "validated.json")
    return (validation.get("outcome") in {"in-meeting-private", "host-not-started"} and
            validation.get("signature") == signature(app, info))


def acquire(lock):
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


def observe():
    deadline = time.monotonic() + 60
    previous = None
    while time.monotonic() < deadline:
        state = verify_zoom("observe")
        if state != previous and state != "unknown":
            logging.info("Zoom reported %s.", state)
        if state in {"in-meeting-private", "in-meeting-privacy-unverified", "passcode-required",
                     "authentication-required", "connection-error", "audio-confirmation"}:
            return state
        previous = state
        time.sleep(3)
    return previous or "unknown"


def dispatch(args, config, url, parameters, app, info):
    scheduled = not args.join_now
    can_continue = lambda: not scheduled or inside_window(config, now())
    if not can_continue():
        logging.info("Skipped outside the Taiwan joining window.")
        return 0

    with (LOGS / "join.lock").open("a") as lock:
        if not acquire(lock):
            logging.info("Skipped concurrent run.")
            return 0
        today = now().date().isoformat()
        state_path = LOGS / "last_dispatch.json"
        if read_json(state_path).get("date") == today:
            logging.info("Skipped duplicate dispatch for %s.", today)
            return 0
        if scheduled and not validation_current(app, info):
            raise RuntimeError("A verified join preflight is required for this Zoom build and configuration.")

        # Keep the system awake on AC only while preparing and observing the join.
        with subprocess.Popen(["/usr/bin/caffeinate", "-s", "-w", str(os.getpid())],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as assertion:
            try:
                if not online(url.hostname, can_continue):
                    logging.warning("Skipped because Zoom was unreachable or the join window expired.")
                    return 1
                check("/usr/bin/open", "-g", "-a", str(app))
                # Zoom may take a few seconds to expose its home controls on a cold start.
                time.sleep(4)
                logging.info("%s", verify_zoom("preflight"))
                verify_zoom("idle")
                if not can_continue() or now().date().isoformat() != today:
                    logging.info("Skipped because the joining window or calendar day expired.")
                    return 0

                # Reserve the day before handing off, even if interrupted during Launch Services dispatch.
                write_json(state_path, {"date": today, "time": now().isoformat()})
                use_native = config["transport"] == "native" and native_handler(info)
                target = join_url(url, parameters, use_native)
                launch = ("/usr/bin/open", "-g", "-a", str(app), target) if use_native else ("/usr/bin/open", target)
                if command(*launch).returncode:
                    raise RuntimeError("Launch Services rejected the join request. The daily dispatch remains reserved.")
                logging.info("Join link dispatched via %s. Attendance is unconfirmed.",
                             "Zoom's native handler" if use_native else "HTTPS")
                state = observe()
                if state != "in-meeting-private":
                    logging.warning("Attendance or camera/mic privacy unconfirmed. Last state: %s. "
                                    "Zoom remains in control of the request.", state)
                    return 1
                logging.info("Zoom displayed in-meeting controls with the mic muted and video off.")
                if args.join_now:
                    write_json(LOGS / "validated.json", {
                        "outcome": "in-meeting-private",
                        "verified_at": now().isoformat(),
                        "signature": signature(app, info),
                    })
                return 0
            finally:
                if assertion.poll() is None:
                    assertion.terminate()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", action="store_true")
    mode.add_argument("--privacy-check", action="store_true")
    mode.add_argument("--inspect-settings", action="store_true")
    mode.add_argument("--permission-check", action="store_true")
    mode.add_argument("--request-accessibility", action="store_true")
    mode.add_argument("--join-now", action="store_true")
    mode.add_argument("--status", action="store_true")
    mode.add_argument("--schedule-probe", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.schedule_probe:
        print(f"{now().isoformat()} launchd calendar probe fired. No meeting request.", flush=True)
        return 0
    os.umask(0o077)
    LOGS.mkdir(mode=0o700, exist_ok=True)
    handler = RotatingFileHandler(LOGS / "autozoom.log", maxBytes=250_000, backupCount=3)
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
    handler.formatter.converter = lambda timestamp: datetime.fromtimestamp(timestamp, ZONE).timetuple()
    logging.basicConfig(level=logging.INFO, handlers=[handler, logging.StreamHandler()],
                        format="%(message)s")
    try:
        if args.inspect_settings:
            print(verify_zoom("inspect-settings"))
            return 0
        if args.permission_check or args.request_accessibility:
            print(verify_zoom("request-permissions" if args.request_accessibility else "permissions"))
            return 0
        config, url, parameters = load_config()
        if not any((args.dry_run, args.privacy_check, args.join_now, args.status)):
            if not inside_window(config, now()):
                logging.info("Skipped outside the Taiwan joining window.")
                return 0
        if mac_timezone() != config["timezone"]:
            raise RuntimeError("The macOS time zone must be Asia/Taipei for the midnight calendar trigger.")
        app, info = find_zoom()
        check("/usr/bin/open", "-Ra", str(app))
        if args.dry_run or args.status:
            print(f"Python {sys.version.split()[0]} at {sys.executable}")
            print(f"Zoom {info['CFBundleShortVersionString']} at {app}")
            print(f"Time zone {mac_timezone()}. zoommtg registered: {native_handler(info)}.")
            if args.status:
                loaded = command("/bin/launchctl", "print", f"gui/{os.getuid()}/{LABEL}").returncode == 0
                calibrated = validation_current(app, info)
                print(f"Nightly agent loaded: {loaded}. Join preflight validation current: {calibrated}.")
                print("Last dispatch:", read_json(LOGS / "last_dispatch.json").get("time", "none"))
            return 0
        if args.privacy_check:
            check("/usr/bin/open", "-g", "-a", str(app))
            time.sleep(4)
            print(verify_zoom("preflight"))
            return 0
        return dispatch(args, config, url, parameters, app, info)
    except (OSError, KeyError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
        # Timeout exceptions may include an invite URL in the command line.
        reason = "Timed out waiting for a macOS command." if isinstance(error, subprocess.TimeoutExpired) else str(error)
        logging.error("%s", reason)
        return 1


if __name__ == "__main__":
    sys.exit(main())
