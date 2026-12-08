"""Verify the calendar hour without opening Zoom, then remove the temporary agents."""
from datetime import datetime, timedelta
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time

project = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(project))
import auto_zoom

domain = f"gui/{os.getuid()}"
base_label = f"com.keith.autozoom.probe.{os.getpid()}"
launchctl = "/bin/launchctl"
# The current login session fired calendar hour 00 at 16:00 Taiwan time.
# Test that observed offset alongside macOS's configured time zone.
offsets = (0, 8)
stamp = auto_zoom.LOGS / "calendar.json"
stamp.unlink(missing_ok=True)

with tempfile.TemporaryDirectory(prefix="calendar-probe-", dir=auto_zoom.LOGS) as directory:
    directory = Path(directory)
    current = auto_zoom.now()
    trigger = (current + timedelta(minutes=1)).replace(second=0, microsecond=0)
    if trigger - current < timedelta(seconds=30):
        trigger += timedelta(minutes=1)
    loaded = []
    verified = None
    try:
        for offset in offsets:
            label = f"{base_label}.{offset}"
            plist = directory / f"{offset}.plist"
            output = directory / f"{offset}.out"
            plist.write_bytes(plistlib.dumps({
                "Label": label,
                "ProgramArguments": [sys.executable, str(project / "auto_zoom.py"), "--schedule-probe"],
                "StartCalendarInterval": {"Hour": (trigger.hour + offset) % 24, "Minute": trigger.minute},
                "LimitLoadToSessionType": "Aqua",
                "StandardOutPath": str(output),
                "StandardErrorPath": str(directory / f"{offset}.err"),
            }))
            subprocess.run(["/usr/bin/plutil", "-lint", str(plist)], check=True)
            subprocess.run([launchctl, "bootstrap", domain, str(plist)], check=True)
            loaded.append(label)
        print(f"Waiting for the dry calendar trigger at {trigger:%H:%M} Taiwan time.", flush=True)
        while auto_zoom.now() < trigger + timedelta(seconds=20):
            for offset in offsets:
                output = directory / f"{offset}.out"
                if output.exists() and "launchd calendar probe fired" in output.read_text():
                    verified = offset
                    print(output.read_text().strip(), flush=True)
                    break
            if verified is not None:
                break
            time.sleep(2)
        if verified is None:
            raise SystemExit("Neither the Taipei calendar hour nor the previously observed fallback fired.")
    finally:
        for label in loaded:
            subprocess.run([launchctl, "bootout", f"{domain}/{label}"], check=True)

auto_zoom.write_json(stamp, {"offset": verified, "verified_at": auto_zoom.now().isoformat()})
print(f"Calendar verification passed. Launchd hour offset from Taipei: +{verified}.")
