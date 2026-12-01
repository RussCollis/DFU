<p align="center"><img src="icon.png" width="128" alt="DFU Restore icon"></p>

# DFU Restore

A Mac app that puts a connected Apple silicon Mac into DFU mode with macvdmtool, then restores a macOS IPSW to it with Apple Configurator's `cfgutil`. It can download the IPSW with mist.

**Version:** 0.2.2
**Owner:** Russell Collis

## Features
- **Tools check.** Finds Apple Configurator, `cfgutil`, `macvdmtool` and `mist`, and shows the path of each.
  - Missing Apple Configurator: links to it in the Mac App Store.
  - Missing `macvdmtool`: clones it from [AsahiLinux/macvdmtool](https://github.com/AsahiLinux/macvdmtool), builds it and installs it in `/usr/local/bin`.
  - Missing `mist`: downloads the signed [mist-cli](https://github.com/ninxsoft/mist-cli) installer package and opens it.
  - Missing Automation Tools: uses the `cfgutil` inside Apple Configurator.
- **Firmware.** Scans an IPSW folder you choose (default `~/IPSW`). If the folder has no IPSW, it lists the firmware mist can download, filtered to signed builds, with betas optional. Downloads are named `Install <name> <version>_<build>.ipsw`.
- **DFU and restore.**
  - Lists connected DFU devices every 3 seconds (`cfgutil --format JSON list`).
  - **Enter DFU Mode** runs `macvdmtool dfu` as root. The first time, it asks for an administrator password once to set up passwordless DFU, and it doesn't ask again.
- **Passwordless DFU.** Copies `macvdmtool` to a root-owned `/Library/PrivilegedHelperTools/com.russcollis.DFURestore.macvdmtool`. Then it adds `/etc/sudoers.d/dfurestore`, after checking it with `visudo`. The rule lets only your account run that one file, with only the `dfu` argument, without a password. To undo it, click **Tools > Passwordless DFU > Remove**.
  - After DFU, the app waits up to 90 seconds for the target to appear in `cfgutil`. Then it selects the target and asks you to confirm the restore. If the target doesn't appear, it logs the raw `cfgutil list` output.
  - **Restore macOS** runs `cfgutil --ecid <ECID> restore -I <ipsw>`, after a confirmation.
- **Firmware checks before erasing.**
  - **SHA-256:** before a restore, the IPSW's size and SHA-256 are compared with Apple's published values from ipsw.me. A damaged or incomplete file stops the restore before anything is erased. A file that passes isn't checked again unless it changes. **Verify Now** runs the check on its own.
  - **Signed for this Mac:** once the target is in DFU mode, ipsw.me confirms that Apple still signs the selected build for that model, e.g. *MacBook Pro (M1 Pro, 14-inch, 2021)*. If it doesn't, the restore confirmation shows a warning and suggests the newest signed builds.
- **Free space check.** Shows the free space in the IPSW folder, and blocks a mist download that won't fit with 2 GB to spare. mist's temporary files go in the IPSW folder, so only that volume needs the space.
- **Progress.** Reads `cfgutil restore` and mist output into a progress bar with the step and percentage, e.g. *Step 2 of 2: Installing System 45%*. They run on a pseudo-terminal, so they send progress live as they do in Terminal. Progress redraws update one log line instead of filling the log.
- **Time left.** During a restore, the Restore panel shows elapsed time and an estimate of the time left in the current step.
- **Stays awake.** This Mac doesn't idle-sleep while a job runs, because a restore fails if the host sleeps.
- **Notifications.** Sends a notification when a restore, download, check or DFU wait finishes or fails, with how long it took. In the background, the Dock icon also gets a ✓ or ! badge.
- **About and Credits.** Credits Apple Configurator, macvdmtool, mist-cli, ipsw.me and the guide this app is based on, with each one's licence. The About panel shows the same credits. The **Help** menu links to each tool's website.
- **Activity log.** Shows live output from every command, with Copy and Clear.
  - Each line shows the time since the job started (`+4:07`).
  - Each command logs how long it took and its exit code, and each job ends with its total time.
  - While a job runs, the progress bar shows a live timer.

## Requirements
- Two Apple silicon Macs, joined by an Apple USB-C charge cable or a Thunderbolt cable in the **DFU port** at both ends.
- An administrator account on the host Mac (for `macvdmtool`).
- Xcode or the Command Line Tools, only if the app has to build `macvdmtool`.

## Getting started
Open `Untitled Project.xcodeproj` in Xcode and build the **MyApp** scheme. The product is `DFU Restore.app`.

```bash
xcodebuild -project "Untitled Project.xcodeproj" -scheme MyApp -configuration Release build
```

The app runs outside the App Sandbox because it launches `cfgutil`, `macvdmtool` and `mist`.

## Usage
1. **Tools**: install anything marked *Not found*, then click **Check Again**.
2. **Firmware**: choose the IPSW folder, then select an IPSW. Or click **Download Firmware…**, select a build and click **Download Selected**.
3. **DFU and Restore**:
   1. Connect the target Mac.
   2. Click **Enter DFU Mode…**. The target appears under *Connected devices*.
   3. Click **Restore macOS…**. The target is erased and restarts into Setup Assistant.

Background reading: [macvdmtool and cfgutil guide](https://reivajpg.github.io/posts/macvdmtool).

## License
MIT © 2026 Russell Collis — see [LICENSE](LICENSE).
