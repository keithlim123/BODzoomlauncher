#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"
project="$(pwd -P)"
label=com.keith.autozoom
domain="gui/$(id -u)"
agents="$HOME/Library/LaunchAgents"
destination="$agents/$label.plist"
python="$(command -v python3)"
"$python" auto_zoom.py --dry-run
"$python" -B - <<'PY'
import sys
import auto_zoom

if auto_zoom.read_json(auto_zoom.LOGS / "calendar.json").get("offset") not in (0, 8):
    sys.exit("Run ./test.sh --calendar and verify the calendar trigger before enabling the schedule.")
app, info = auto_zoom.find_zoom()
if not auto_zoom.validation_current(app, info):
    sys.exit("Enable after the approved join test validates the privacy preflight and native Zoom handoff.")
PY
if /bin/launchctl print "$domain/$label" >/dev/null 2>&1; then
    printf '%s\n' 'The nightly LaunchAgent is already loaded. Uninstall before reinstalling.'
    exit 0
fi
if [ -e "$destination" ]; then
    printf '%s\n' "Existing agent at $destination. Run ./uninstall.sh before reinstalling." >&2
    exit 1
fi
mkdir -p "$agents"
temporary="$(mktemp "$agents/.$label.XXXXXXXX")"
trap 'rm -f "$temporary"' EXIT
"$python" -B - "$python" "$project" "$temporary" <<'PY'
from pathlib import Path
import plistlib
import sys
import auto_zoom

python, project, destination = sys.argv[1:]
project = Path(project)
with (project / "com.keith.autozoom.plist").open("rb") as source:
    agent = plistlib.load(source)
agent["ProgramArguments"] = [python, str(project / "auto_zoom.py")]
offset = auto_zoom.read_json(auto_zoom.LOGS / "calendar.json")["offset"]
if offset:
    agent["StartCalendarInterval"] = [agent["StartCalendarInterval"], {"Hour": offset, "Minute": 0}]
for key in ("StandardOutPath", "StandardErrorPath"):
    agent[key] = str(project / "logs" / Path(agent[key]).name)
with open(destination, "wb") as output:
    plistlib.dump(agent, output)
PY
/usr/bin/plutil -lint "$temporary"
/bin/ln "$temporary" "$destination"
if ! /bin/launchctl enable "$domain/$label" ||
   ! /bin/launchctl bootstrap "$domain" "$destination"; then
    rm -f "$destination"
    exit 1
fi
printf '%s\n' 'Nightly Zoom LaunchAgent enabled at 00:00 Asia/Taipei.'
