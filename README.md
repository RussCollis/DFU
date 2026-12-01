<p align="center"><img src="icon.png" width="128" alt="DFU Restore icon"></p>

# DFU Restore

A Mac app that puts a connected Apple silicon Mac into DFU mode with macvdmtool, then restores a macOS IPSW to it with Apple Configurator's `cfgutil`. It can download the IPSW with mist.

**Version:** 0.1.3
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
- **About and Credits.** Credits Apple Configurator, macvdmtool, mist-cli, ipsw.me and the guide this app is based on, with each one's licence. The About panel shows the same credits. The **Help** menu links to each tool's website.
- **Activity log.** Shows live output from every command, with Copy and Clear.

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
