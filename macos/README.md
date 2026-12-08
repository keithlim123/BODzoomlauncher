# Nightly Zoom joiner

The LaunchAgent starts the Python script nightly at 00:00 Asia/Taipei. A delayed run can send a meeting request through the end of the 00:10 minute. A manual test can run at other times. Both share a local lock and allow at most one meeting-link dispatch per Taiwan calendar day.

## Setup

Copy config.example.json to config.json and enter your meeting link locally.

1. Open Zoom Workplace, sign in if the meeting requires it, and open Settings. Under **Meetings & webinars** and **Audio**, enable **Keep my camera off**, **Keep my microphone muted**, and **Automatically connect to computer audio**. Disable **Show video preview first**. Exact wording can vary by Zoom build. Close Settings and return to Zoom Home. [Zoom Workplace settings](https://support.zoom.com/hc/en/article?id=zm_kb&sysparm_article=KB0060612)
2. Run `./test.sh --build` if the verifier app is missing. Double-click the verifier or run `python3 auto_zoom.py --request-accessibility` to open the macOS permission prompt. In **System Settings → Privacy & Security → Accessibility**, add and enable **Auto Zoom Privacy Verifier.app** from this directory. This permission lets the helper read Zoom's controls and open and close its Settings window. The helper uses local Accessibility APIs and does not need Screen Recording, Automation access to System Events, or administrator access. Run `python3 auto_zoom.py --permission-check` to check whether macOS grants access to the bundled verifier.
3. Run `python3 auto_zoom.py --privacy-check`. It opens Zoom and checks the settings without sending a meeting request. If a Zoom update, different interface language, lock screen, or dialog hides a required control, the checker stops and records the reason. The verifier recognizes English controls.
4. With approval for a live test, run `python3 auto_zoom.py --join-now`. The host must make the meeting available, and admission may require host action. Look for the in-meeting **Unmute** and **Start Video** controls. The script records an in-meeting validation when it observes both controls alongside the meeting exit control. The stamp binds the verifier, script, configuration, path to Zoom, and Zoom build. A dispatch that reached Launch Services reserves the rest of that Taiwan day, even if admission fails.
5. Run `./test.sh --calendar` to load and remove a short-lived, log-only calendar job. Run `./install.sh` from the project directory when the privacy and calendar tests pass. The installer requires passing calendar and join preflight validation results. It reloads no existing job and creates a LaunchAgent with absolute paths, no login trigger and no restart loop.

`./uninstall.sh` removes the schedule and keeps local logs. To pause temporarily, run `launchctl bootout "gui/$(id -u)/com.keith.autozoom"`. To resume, run `launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.keith.autozoom.plist"`. Run `python3 auto_zoom.py --status` to see whether the agent is loaded, whether the join preflight validation is current and when the last handoff occurred. The template uses the requested 00:00 launchd calendar entry. On this Mac, the initial login session fired hour 00 at 16:00 Taiwan time. If the calendar probe confirms that offset, the installer adds an 08:00 calendar entry as a fallback. Only invocations in the Taiwan joining window can open Zoom. After a reboot, sign in to start your user agent. If the calendar behavior changes, rerun the calendar probe and reinstall. [Apple launchd calendar behavior](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/ScheduledJobs.html)

## Logs and recovery

```sh
tail -n 40 logs/autozoom.log
tail -n 40 logs/launchd.err.log
```

The execution log uses Taiwan time and rotates. A native link handoff only confirms that macOS accepted the request. If Zoom exposes the relevant controls, the script distinguishes waiting for the host, the waiting room, passcode and authentication prompts, and an in-meeting window. Unknown dialogs are left for manual handling. Zoom handles any reconnection after handoff. The script retries the initial network reachability check up to four times and sends the meeting request at most once. It never presses meeting, audio, camera, or screen-sharing controls and does not leave or close Zoom after joining.

The native route uses the installed Zoom handler. If Zoom lacks that handler, the script uses the original HTTPS meeting link. Set `transport` to `https` only if needed to test the browser handoff. Depending on browser settings, HTTPS may require confirmation. A changed configuration or client build requires another approved live test.

## Sleep and stronger privacy

Keep the Mac plugged in and the lid open. This Mac's AC configuration had idle system sleep disabled and a 20-minute display sleep timer when inspected. The launcher uses an AC-only `caffeinate` assertion during the bounded join attempt and releases it before exiting. The assertion does not wake a sleeping Mac, keep the display lit, prevent ordinary lid-close sleep, or cover the entire meeting. If the user session is logged out or the Mac is off, the agent cannot run. A locked or sleeping session may prevent Zoom controls from being available. A wake after the joining window skips the meeting. Apple's `pmset` supports scheduled wake but configuring it is a system-wide change and requires administrator access. [Apple scheduled wake documentation](https://support.apple.com/guide/mac-help/mchl40376151/mac)

For a stronger device-level barrier, you can turn off Zoom's camera and microphone permissions in **System Settings → Privacy & Security**. This affects your regular Zoom calls too. Camera use and speaking through Zoom require restoring those permissions. You may need to relaunch Zoom after changing them. Test the resulting audio behavior with approval before enabling the nightly run, since mic denial may change the in-meeting control or cause a prompt.
