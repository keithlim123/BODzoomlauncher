# Windows setup

Use Windows 10 or 11 with Zoom Workplace installed, signed in, and using its English Home interface. Open **Windows PowerShell** 5.1 in this folder. The Windows version uses Task Scheduler and UI Automation included with Windows.

1. Copy the example config and set your meeting invite locally.

   ```powershell
   Copy-Item .\config.example.json .\config.json
   notepad .\config.json
   ```

2. Set Windows to **(UTC+08:00) Taipei**. In Zoom Settings, enable **Keep my camera off**, **Keep my microphone muted**, and **Automatically connect to computer audio**. Disable **Show video preview first**. Return to Zoom Home. [Zoom settings](https://support.zoom.com/hc/en/article?id=zm_kb&sysparm_article=KB0060612)

3. Perform the dry checks. The privacy check opens Zoom Settings and reads the controls. It stops if it cannot verify the window or any required setting.

   ```powershell
   .\auto-zoom.ps1 -Mode SelfTest
   .\auto-zoom.ps1 -Mode DryRun
   .\auto-zoom.ps1 -Mode PrivacyCheck
   ```

4. When you are ready to send a real test request, run the following while the host is available and check that Zoom displays **Unmute** and **Start Video**. A native handoff or a waiting screen is logged separately from verified attendance. A request reserves that Taipei calendar day, even if the host hasn't started yet.

   ```powershell
   .\auto-zoom.ps1 -Mode JoinNow
   ```

5. Install the task after the test. The task runs with your signed-in desktop session. A delayed run will only send a request before 00:11 Taipei time with the default settings.

   ```powershell
   .\auto-zoom.ps1 -Mode Install
   .\auto-zoom.ps1 -Mode Status
   ```

You can add **-Wake** to the install command to request Task Scheduler wake timers. The PC must support a wake timer and have it enabled in its power plan. The task uses AC power defaults. Sign in and leave the session available to Zoom. An off display is compatible with an awake PC. A locked Windows desktop, sleep mode, or lid policy can prevent Zoom from exposing the controls. [Microsoft Task Scheduler wake settings](https://learn.microsoft.com/en-us/powershell/module/scheduledtasks/new-scheduledtasksettingsset)

To view logs or remove this task:

```powershell
Get-Content .\logs\autozoom.log -Tail 30
.\auto-zoom.ps1 -Mode Uninstall
```

This Windows port needs its first UI and scheduling test on the ASUS. If your Zoom build exposes different controls, the privacy check stops before sending the link.
