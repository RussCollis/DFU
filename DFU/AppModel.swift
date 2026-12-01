import Foundation
import AppKit
import Observation

@Observable
final class AppModel {
    var page: Page = .tools
    var tools = ToolInventory()
    var toolsChecked = false

    // Firmware
    var ipswFolder: String {
        didSet {
            UserDefaults.standard.set(ipswFolder, forKey: Keys.folder)
            scanFolder()
        }
    }
    var localFirmware: [LocalIPSW] = []
    var selectedIPSWPath: String? {
        didSet { UserDefaults.standard.set(selectedIPSWPath, forKey: Keys.selectedIPSW) }
    }
    var remoteFirmware: [RemoteFirmware] = []
    var includeBetas = false
    var signedOnly = true
    var selectedRemoteBuild: String?
    var showDownloadPanel = false

    // Devices
    var devices: [ConnectedDevice] = []
    var selectedECID: String?
    var deviceError: String?
    /// Raw output of the last `cfgutil list`, logged if a device never shows up.
    private var lastDeviceListOutput = ""
    /// Set when the target reaches DFU mode, to show the erase-and-restore confirmation straight away.
    var confirmRestore = false
    private var cancelRequested = false

    // Progress
    var log: [LogLine] = []
    var activity: Activity?
    var statusLine = ""
    private var runner: CommandRunner?

    private enum Keys {
        static let folder = "ipswFolder"
        static let selectedIPSW = "selectedIPSW"
    }

    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "IPSW").path

    init() {
        ipswFolder = UserDefaults.standard.string(forKey: Keys.folder) ?? Self.defaultFolder
        selectedIPSWPath = UserDefaults.standard.string(forKey: Keys.selectedIPSW)
        scanFolder()
    }

    var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var selectedIPSW: LocalIPSW? {
        localFirmware.first { $0.id == selectedIPSWPath }
    }

    var visibleRemoteFirmware: [RemoteFirmware] {
        remoteFirmware.filter { (!signedOnly || $0.signed) && (includeBetas || !$0.beta) }
    }

    var isBusy: Bool { activity != nil }

    var isRestoring: Bool {
        if case .restoring = activity { return true }
        return false
    }

    // MARK: - Tools

    func checkTools() async {
        tools = await Task.detached { ToolInventory.detect() }.value
        toolsChecked = true
        // Land on the first page that still needs attention.
        if page == .tools, tools.allReady {
            page = localFirmware.isEmpty ? .firmware : .restore
        }
    }

    func openAppStore() {
        NSWorkspace.shared.open(ToolInventory.appStoreURL)
    }

    func openConfigurator() {
        guard let app = tools.configuratorApp else { return openAppStore() }
        NSWorkspace.shared.openApplication(at: app, configuration: .init())
    }

    /// Downloads the latest signed mist-cli installer package from GitHub and opens it in Installer.
    func installMist() async {
        guard !isBusy else { return }
        activity = .installing("mist")
        defer { activity = nil }
        append("Looking up the latest mist-cli release on GitHub…", .info)
        do {
            struct Release: Decodable {
                struct Asset: Decodable { let name: String; let browser_download_url: URL }
                let tag_name: String
                let assets: [Asset]
            }
            let (data, _) = try await URLSession.shared.data(from: ToolInventory.mistLatestReleaseAPI)
            let release = try JSONDecoder().decode(Release.self, from: data)
            guard let asset = release.assets.first(where: { $0.name.hasSuffix(".pkg") }) else {
                append("Release \(release.tag_name) has no .pkg file. Opening the releases page instead.", .error)
                NSWorkspace.shared.open(ToolInventory.mistURL.appending(path: "releases/latest"))
                return
            }
            append("Downloading \(asset.name)…", .info)
            let (temporary, _) = try await URLSession.shared.download(from: asset.browser_download_url)
            // Each download goes in its own new folder.
            let folder = FileManager.default.temporaryDirectory.appending(path: "mist-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let package = folder.appending(path: asset.name)
            try FileManager.default.moveItem(at: temporary, to: package)
            append("Opening \(asset.name) in Installer. Check again here when it finishes.", .success)
            NSWorkspace.shared.open(package)
        } catch {
            append("Couldn't download mist: \(error.localizedDescription)", .error)
        }
    }

    /// Clones and builds macvdmtool, then installs it to /usr/local/bin (asks for an admin password).
    func installMacvdmtool() async {
        guard !isBusy else { return }
        guard tools.hasDeveloperTools else {
            append("Building macvdmtool needs the Command Line Tools. Install them, then try again.", .error)
            _ = try? await CommandRunner().run("/usr/bin/xcode-select", ["--install"])
            return
        }
        activity = .installing("macvdmtool")
        defer { activity = nil }

        let folder = FileManager.default.temporaryDirectory.appending(path: "macvdmtool-\(UUID().uuidString)")
        let source = folder.appending(path: "macvdmtool")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            append("Couldn't create a build folder: \(error.localizedDescription)", .error)
            return
        }

        guard await runStep("/usr/bin/git", ["clone", "--depth", "1", ToolInventory.macvdmtoolURL.absoluteString + ".git", source.path]) == 0,
              await runStep("/usr/bin/make", ["-C", source.path]) == 0 else {
            append("macvdmtool didn't build. See the output above.", .error)
            return
        }
        let binary = source.appending(path: "macvdmtool").path
        // Sets up passwordless DFU in the same prompt, so this is the only time a password is needed.
        let install = "/bin/mkdir -p /usr/local/bin && /usr/bin/install -m 755 \(binary.shellQuoted) /usr/local/bin/macvdmtool && "
            + dfuHelperSetupCommand(source: binary)
        if await runAsAdmin(install, prompt: "DFU Restore needs to install macvdmtool. You won't be asked again when entering DFU mode.") == 0 {
            append("Installed macvdmtool in /usr/local/bin and set up DFU mode without a password.", .success)
        } else {
            append("macvdmtool wasn't installed.", .error)
        }
        await checkTools()
    }

    // MARK: - Local firmware

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.message = "Choose the folder that holds your IPSW files."
        panel.directoryURL = URL(fileURLWithPath: ipswFolder)
        if panel.runModal() == .OK, let url = panel.url {
            ipswFolder = url.path
        }
    }

    func revealFolder() {
        let url = URL(fileURLWithPath: ipswFolder)
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func scanFolder() {
        let folder = URL(fileURLWithPath: ipswFolder)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        localFirmware = urls
            .filter { $0.pathExtension.lowercased() == "ipsw" }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                return LocalIPSW(url: url, size: Int64(values?.fileSize ?? 0),
                                 modified: values?.contentModificationDate ?? .distantPast)
            }
            .sorted { $0.modified > $1.modified }

        // Keep the saved choice if it's still here, otherwise pick the newest file.
        if selectedIPSW == nil {
            selectedIPSWPath = localFirmware.first?.id
        }
        if localFirmware.isEmpty { showDownloadPanel = true }
    }

    // MARK: - mist

    func loadRemoteFirmware() async {
        guard !isBusy, let mist = tools.mist else { return }
        activity = .listingFirmware
        defer { activity = nil }

        let folder = FileManager.default.temporaryDirectory.appending(path: "mist-list-\(UUID().uuidString)")
        let export = folder.appending(path: "firmware.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Always ask for betas; the toggle filters locally so it doesn't need another fetch.
        let status = await runStep(mist, ["list", "firmware", "--include-betas", "--export", export.path, "--quiet", "--no-ansi"])
        guard status == 0, let data = try? Data(contentsOf: export) else {
            append("mist couldn't list the available firmware.", .error)
            return
        }
        do {
            remoteFirmware = try JSONDecoder().decode([RemoteFirmware].self, from: data)
            append("mist found \(remoteFirmware.count) firmware builds.", .success)
            if selectedRemoteBuild == nil { selectedRemoteBuild = visibleRemoteFirmware.first?.build }
        } catch {
            append("Couldn't read mist's firmware list: \(error.localizedDescription)", .error)
        }
    }

    func downloadSelectedFirmware() async {
        guard !isBusy, let mist = tools.mist,
              let firmware = remoteFirmware.first(where: { $0.build == selectedRemoteBuild }) else { return }
        let label = "\(firmware.name) \(firmware.version) (\(firmware.build))"
        activity = .downloading(label)
        defer { activity = nil }

        // Matches the existing naming, e.g. "Install macOS Golden Gate 27.2_26B123.ipsw".
        var arguments = ["download", "firmware", firmware.build,
                         "--output-directory", ipswFolder,
                         "--firmware-name", "Install %NAME% %VERSION%_%BUILD%.ipsw",
                         "--no-ansi"]
        if firmware.beta { arguments.append("--include-betas") }

        let status = await runStep(mist, arguments)
        if status == 0 {
            append("Downloaded \(label) to \(ipswFolder).", .success)
            let expected = URL(fileURLWithPath: ipswFolder)
                .appending(path: "Install \(firmware.name) \(firmware.version)_\(firmware.build).ipsw").path
            scanFolder()
            if localFirmware.contains(where: { $0.id == expected }) { selectedIPSWPath = expected }
            showDownloadPanel = false
        } else {
            append("The download didn't finish (exit code \(status.map(String.init) ?? "?")).", .error)
        }
    }

    // MARK: - Devices, DFU and restore

    /// Polls cfgutil for attached devices until the task is cancelled.
    func watchDevices() async {
        while !Task.isCancelled {
            // Don't talk to cfgutil while it's restoring.
            if !isRestoring { await refreshDevices() }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func refreshDevices() async {
        guard let cfgutil = tools.cfgutil else {
            devices = []
            return
        }
        do {
            let result = try await CommandRunner().run(cfgutil, ["--format", "JSON", "list"])
            lastDeviceListOutput = result.output
            devices = Self.parseDevices(result.output)
            deviceError = result.status == 0 ? nil : "cfgutil list failed (exit code \(result.status)). See Activity Log."
        } catch {
            deviceError = error.localizedDescription
        }
        if let selectedECID, !devices.contains(where: { $0.ecid == selectedECID }) { self.selectedECID = nil }
        if selectedECID == nil, devices.count == 1 { selectedECID = devices.first?.ecid }
    }

    /// cfgutil JSON looks like {"Output": {"0xECID": {"deviceType": …, "name": …, "locationID": …}}, "Devices": [...]}.
    static func parseDevices(_ output: String) -> [ConnectedDevice] {
        guard let start = output.firstIndex(of: "{"),
              let data = String(output[start...]).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = root["Output"] as? [String: Any] else { return [] }
        return entries.compactMap { key, value in
            guard let info = value as? [String: Any] else { return nil }
            let ecid = (info["ECID"] as? String) ?? key
            let location = info["locationID"].map { "\($0)" } ?? ""
            return ConnectedDevice(ecid: ecid,
                                   deviceType: info["deviceType"] as? String ?? "Unknown",
                                   name: info["name"] as? String ?? "",
                                   location: location)
        }
        .sorted { $0.ecid < $1.ecid }
    }

    /// Shell command (run as root) that copies macvdmtool to a root-owned path and adds a sudoers rule
    /// letting only this user run `<helper> dfu` without a password. The rule is checked with visudo first.
    private func dfuHelperSetupCommand(source: String) -> String {
        let helper = ToolInventory.dfuHelperPath
        // Use the account name when it needs no sudoers escaping, otherwise the numeric user ID.
        let user = NSUserName()
        let safe = user.range(of: "^[A-Za-z_][A-Za-z0-9._-]*$", options: .regularExpression) != nil
        let rule = "\(safe ? user : "#\(getuid())") ALL=(root) NOPASSWD: \(helper) dfu"
        return [
            "/bin/mkdir -p /Library/PrivilegedHelperTools",
            "/usr/bin/install -o root -g wheel -m 755 \(source.shellQuoted) \(helper.shellQuoted)",
            "tmp=$(/usr/bin/mktemp /tmp/dfurestore.XXXXXX)",
            "/usr/bin/printf '%s\\n' \(rule.shellQuoted) > \"$tmp\"",
            "/usr/sbin/visudo -cqf \"$tmp\"",
            "/usr/bin/install -o root -g wheel -m 440 \"$tmp\" \(ToolInventory.sudoersPath)",
            "/bin/rm -f \"$tmp\"",
        ].joined(separator: " && ")
    }

    /// One admin prompt to let DFU mode run without a password from then on.
    @discardableResult
    func setUpPasswordlessDFU() async -> Bool {
        guard let macvdmtool = tools.macvdmtool else { return false }
        let status = await runAsAdmin(dfuHelperSetupCommand(source: macvdmtool),
                                      prompt: "DFU Restore needs administrator access once, so it can enter DFU mode without asking again.")
        await checkTools()
        if status == 0, tools.dfuHelperReady {
            append("DFU mode no longer needs a password.", .success)
            return true
        }
        append("Passwordless DFU wasn't set up.", .error)
        return false
    }

    func removePasswordlessDFU() async {
        guard !isBusy else { return }
        let command = "/bin/rm -f \(ToolInventory.sudoersPath.shellQuoted) \(ToolInventory.dfuHelperPath.shellQuoted)"
        if await runAsAdmin(command, prompt: "DFU Restore needs administrator access to remove its sudoers rule.") == 0 {
            append("Removed passwordless DFU. Entering DFU mode will ask for a password again.", .success)
        }
        await checkTools()
    }

    /// Reboots the Mac on the other end of the DFU-port cable into DFU mode with macvdmtool (as root).
    func enterDFU() async {
        guard !isBusy, tools.macvdmtool != nil else { return }
        activity = .enteringDFU
        defer { activity = nil }

        // First time only: one password prompt installs the helper and sudoers rule.
        if !tools.dfuHelperReady {
            guard await setUpPasswordlessDFU() else { return }
        }
        await refreshDevices()
        let before = Set(devices.map(\.ecid))
        let status = await runStep("/usr/bin/sudo", ["-n", ToolInventory.dfuHelperPath, "dfu"])
        guard status == 0 else {
            append("macvdmtool couldn't put the Mac into DFU mode. Make sure the cable is in the DFU port on both Macs.", .error)
            return
        }

        // Carry straight on: wait for cfgutil to see the target, then offer the restore.
        activity = .waitingForDFU
        append("Waiting for the target Mac to appear in DFU mode…", .info)
        guard let device = await waitForDFUDevice(excluding: before, timeout: .seconds(90)) else {
            if cancelRequested { return }
            append("No device appeared in DFU mode within 90 seconds. cfgutil list returned:", .error)
            append(lastDeviceListOutput.isEmpty ? "(no output)" : lastDeviceListOutput, .output)
            append("Check the cable is in the DFU port on both Macs and that Apple Configurator shows the device. Then try again.", .info)
            return
        }
        selectedECID = device.ecid
        append("Found \(device.deviceType) (ECID \(device.ecid)) in DFU mode.", .success)
        page = .restore
        if selectedIPSW != nil {
            confirmRestore = true
        } else {
            append("Choose an IPSW on the Firmware page to restore it.", .info)
        }
    }

    /// Polls cfgutil until a device that wasn't there before DFU appears. After 10 seconds any listed
    /// device counts, in case the target was already in DFU mode from an earlier attempt.
    private func waitForDFUDevice(excluding before: Set<String>, timeout: Duration) async -> ConnectedDevice? {
        cancelRequested = false
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout, !cancelRequested {
            await refreshDevices()
            if let device = devices.first(where: { !before.contains($0.ecid) }) {
                return device
            }
            if ContinuousClock.now - start > .seconds(10), let device = devices.first {
                return device
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return nil
    }

    func restore() async {
        guard !isBusy, let cfgutil = tools.cfgutil, let ipsw = selectedIPSW else { return }
        activity = .restoring(ipsw.name)
        defer { activity = nil }

        var arguments: [String] = []
        if let selectedECID { arguments += ["--ecid", selectedECID] }
        arguments += ["restore", "-I", ipsw.url.path]

        let status = await runStep(cfgutil, arguments)
        if status == 0 {
            append("Restore finished. The target Mac restarts into Setup Assistant.", .success)
        } else {
            append("The restore failed (exit code \(status.map(String.init) ?? "?")). See the output above.", .error)
        }
        await refreshDevices()
    }

    func cancelActivity() {
        cancelRequested = true
        runner?.cancel()
        append("Cancelled.", .info)
    }

    // MARK: - Log and process helpers

    func append(_ text: String, _ kind: LogLine.Kind) {
        log.append(LogLine(text: text, kind: kind))
        if log.count > 5000 { log.removeFirst(log.count - 5000) }
        if kind != .command { statusLine = text }
    }

    func clearLog() { log.removeAll() }

    func copyLog() {
        let text = log.map { "[\($0.date.formatted(date: .omitted, time: .standard))] \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Runs one command, streaming its output into the log. Returns nil if it couldn't start.
    @discardableResult
    private func runStep(_ executable: String, _ arguments: [String], echo: String? = nil) async -> Int32? {
        let runner = CommandRunner()
        self.runner = runner
        defer { self.runner = nil }
        append("$ " + (echo ?? ([executable] + arguments).map { $0.contains(" ") ? $0.shellQuoted : $0 }.joined(separator: " ")), .command)

        var status: Int32?
        do {
            for try await event in runner.stream(executable, arguments) {
                switch event {
                case .output(let line): append(line, .output)
                case .exit(let code): status = code
                }
            }
        } catch {
            append("Couldn't run \(executable): \(error.localizedDescription)", .error)
            return nil
        }
        return status
    }

    /// Runs a shell command as root through the standard macOS administrator prompt.
    private func runAsAdmin(_ command: String, prompt: String) async -> Int32? {
        func escape(_ string: String) -> String {
            string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let script = "do shell script \"\(escape(command)) 2>&1\" with prompt \"\(escape(prompt))\" with administrator privileges"
        return await runStep("/usr/bin/osascript", ["-e", script], echo: "sudo " + command)
    }
}
