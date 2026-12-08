#!/bin/sh
set -eu
label=com.keith.autozoom
target="gui/$(id -u)/$label"
if /bin/launchctl print "$target" >/dev/null 2>&1; then
    /bin/launchctl bootout "$target"
fi
rm -f "$HOME/Library/LaunchAgents/$label.plist"
printf '%s\n' 'Nightly Zoom LaunchAgent removed. Project logs are available in the logs directory.'
