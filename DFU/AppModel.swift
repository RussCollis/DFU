import Foundation
import AppKit
import Observation
import UserNotifications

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

    // Firmware checks
    /// Whether the selected IPSW suits the selected target Mac, from ipsw.me.
    var compatibility: Compatibility = .unknown("Select a target Mac and an IPSW.")
    /// Friendly names from ipsw.me, keyed by model identifier ("MacBookPro18,3" → "MacBook Pro (M1 Pro, 14-inch, 2021)").
    var deviceNames: [String: String] = [:]
    private var deviceInfo: [String: IPSWMeDevice] = [:]
    private var ipswBuilds: [String: IPSWBuild] = [:]
    /// IPSWs whose SHA-256 matched Apple's, keyed by path, size and modification date so a changed file is checked again.
    private var verifiedKeys: Set<String> {
        didSet { UserDefaults.standard.set(Array(verifiedKeys), forKey: Keys.verified) }
    }
    private var hashTask: Task<String, Error>?

    // Progress
    var log: [LogLine] = []
    var activity: Activity? {
        didSet {
            // Time each job from its first activity to the end, even if it changes stage on the way (DFU, then waiting).
            if oldValue == nil, let activity {
                activityStarted = .now
                activityStartTitle = activity.title
                append("Started: \(activity.title)", .info)
                sleepAssertion = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                       reason: activity.title)
                requestNotificationPermissionOnce()
            } else if activity == nil, let started = activityStarted {
                let title = activityStartTitle.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
                append("\(title) took \(Date.now.timeIntervalSince(started).spoken).", .info)
                activityStarted = nil
                progress = nil
                if let sleepAssertion { ProcessInfo.processInfo.endActivity(sleepAssertion) }
                sleepAssertion = nil
            }
        }
    }
    /// When the current job started. Drives the elapsed column in the log and the timer in the progress bar.
    private(set) var activityStarted: Date?
    private var activityStartTitle = ""
    var statusLine = ""
    /// Progress of the current step, parsed from cfgutil or mist output, or from the SHA-256 check.
    var progress: JobProgress? {
        didSet {
            // Each new step (label) restarts the rate used for the time estimate.
            if progress?.label != oldValue?.label {
                progressStepStart = progress.map { (Date.now, $0.fraction) }
            }
        }
    }
    private var progressStepStart: (date: Date, fraction: Double)?

    /// Estimated time left in the current step, from its rate so far. Nil until there's enough to go on
    /// (20 seconds and 2% into the step), so early guesses don't jump around.
    var progressRemaining: TimeInterval? {
        guard let progress, let start = progressStepStart, progress.fraction < 1 else { return nil }
        let elapsed = Date.now.timeIntervalSince(start.date)
        let done = progress.fraction - start.fraction
        guard elapsed >= 20, done >= 0.02 else { return nil }
        return (1 - progress.fraction) * elapsed / done
    }
    /// The log line being rewritten in place by progress updates, so redraws don't flood the log.
    private var progressLogID: UUID?
    private var runner: CommandRunner?
    /// Stops idle sleep while a job runs; a restore fails if this Mac sleeps halfway through.
    private var sleepAssertion: NSObjectProtocol?
    private var askedForNotifications = false

    private enum Keys {
        static let folder = "ipswFolder"
        static let selectedIPSW = "selectedIPSW"
        static let verified = "verifiedIPSWs"
    }

    static let defaultFolder = FileManager.default.homeDirectoryForCurrentUser.appending(path: "IPSW").path

    init() {
        ipswFolder = UserDefaults.standard.string(forKey: Keys.folder) ?? Self.defaultFolder
        selectedIPSWPath = UserDefaults.standard.string(forKey: Keys.selectedIPSW)
        verifiedKeys = Set(UserDefaults.standard.stringArray(forKey: Keys.verified) ?? [])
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

    var isVerifying: Bool {
        if case .verifying = activity { return true }
        return false
    }

    /// Time since the current job started, for notifications ("12 min, 3 sec").
    private var jobElapsed: String {
        activityStarted.map { Date.now.timeIntervalSince($0).spoken } ?? ""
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
        if let problem = spaceProblem(for: firmware) {
            append(problem, .error)
            return
        }
        activity = .downloading(label)
        defer { activity = nil }

        // Matches the existing naming, e.g. "Install macOS Golden Gate 27.2_26B123.ipsw".
        // mist's temporary folder goes in the IPSW folder, so only one volume needs the space.
        var arguments = ["download", "firmware", firmware.build,
                         "--output-directory", ipswFolder,
                         "--firmware-name", "Install %NAME% %VERSION%_%BUILD%.ipsw",
                         "--temporary-directory", URL(fileURLWithPath: ipswFolder).appending(path: ".mist-download").path,
                         "--no-ansi"]
        if firmware.beta { arguments.append("--include-betas") }

        let status = await runStep(mist, arguments, terminal: true)
        if status == 0 {
            append("Downloaded \(label) to \(ipswFolder).", .success)
            let expected = URL(fileURLWithPath: ipswFolder)
                .appending(path: "Install \(firmware.name) \(firmware.version)_\(firmware.build).ipsw").path
            scanFolder()
            if localFirmware.contains(where: { $0.id == expected }) { selectedIPSWPath = expected }
            showDownloadPanel = false
            notify("Download finished", "\(label) downloaded in \(jobElapsed).", success: true)
        } else if !cancelRequested {
            append("The download didn't finish (exit code \(status.map(String.init) ?? "?")).", .error)
            notify("Download failed", "\(label) didn't finish downloading.", success: false)
        }
    }

    /// Margin left free after a download, so the disk doesn't fill completely.
    private static let spaceMargin: Int64 = 2_000_000_000

    /// Free space in the IPSW folder, e.g. "312 GB free on Macintosh HD".
    var freeSpaceDescription: String? {
        IPSWInspector.freeSpace(near: ipswFolder).map {
            "\($0.bytes.formatted(.byteCount(style: .file))) free on \($0.volume)"
        }
    }

    /// Why a download wouldn't fit, or nil if it does.
    func spaceProblem(for firmware: RemoteFirmware) -> String? {
        guard let free = IPSWInspector.freeSpace(near: ipswFolder) else { return nil }
        let needed = firmware.size + Self.spaceMargin
        guard free.bytes < needed else { return nil }
        return "Not enough space on \(free.volume): \(firmware.name) \(firmware.version) needs "
            + "\(needed.formatted(.byteCount(style: .file))) (including 2 GB to spare), "
            + "but only \(free.bytes.formatted(.byteCount(style: .file))) is free."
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
        cancelRequested = false
        activity = .enteringDFU
        defer { activity = nil }

        // First time only: one password prompt installs the helper and sudoers rule.
        if !tools.dfuHelperReady {
            append("Passwordless DFU isn't set up yet: \(ToolInventory.dfuHelperProblem() ?? "unknown reason").", .info)
            guard await setUpPasswordlessDFU() else { return }
        }
        await refreshDevices()
        let before = Set(devices.map(\.ecid))
        var status = await runDFUHelper()
        if status == Self.sudoNeedsPassword {
            // The files are there but sudo still wants a password (e.g. the rule was edited). Set it up again once.
            append("sudo still asked for a password, so setting up passwordless DFU again.", .info)
            guard await setUpPasswordlessDFU() else { return }
            status = await runDFUHelper()
        }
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
            notify("Target Mac not found", "No device appeared in DFU mode within 90 seconds.", success: false)
            return
        }
        selectedECID = device.ecid
        append("Found \(device.deviceType) (ECID \(device.ecid)) in DFU mode.", .success)
        notify("Target Mac is in DFU mode", "\(device.deviceType) is ready to restore.", success: true)
        page = .restore
        await checkCompatibility()
        if selectedIPSW != nil {
            confirmRestore = true
        } else {
            append("Choose an IPSW on the Firmware page to restore it.", .info)
        }
    }

    /// Marker status for "sudo -n refused because it needs a password".
    private static let sudoNeedsPassword: Int32 = -1001

    /// Runs `sudo -n <helper> dfu`. Returns sudoNeedsPassword if sudo refused without the rule.
    private func runDFUHelper() async -> Int32? {
        let firstLine = log.count
        let status = await runStep("/usr/bin/sudo", ["-n", ToolInventory.dfuHelperPath, "dfu"])
        let refused = log[min(firstLine, log.count)...].contains { $0.text.contains("a password is required") }
        return refused ? Self.sudoNeedsPassword : status
    }

    /// Polls cfgutil until a device that wasn't there before DFU appears. After 10 seconds any listed
    /// device counts, in case the target was already in DFU mode from an earlier attempt.
    private func waitForDFUDevice(excluding before: Set<String>, timeout: Duration) async -> ConnectedDevice? {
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
        cancelRequested = false
        // Check the file before erasing anything. A verified file isn't hashed again.
        if !isVerified(ipsw) {
            activity = .verifying(ipsw.name)
            switch await verify(ipsw) {
            case .verified:
                break
            case .mismatch(let reason):
                append(reason, .error)
                append("Restore stopped before erasing the target. Download the IPSW again.", .error)
                notify("Restore stopped", "\(ipsw.name) failed its SHA-256 check.", success: false)
                activity = nil
                return
            case .unavailable(let reason):
                if cancelRequested { activity = nil; return }
                append("\(reason) Restoring without a checksum check.", .info)
            }
        }
        if let warning = compatibility.warning {
            append("Warning: \(warning)", .error)
        }
        activity = .restoring(ipsw.name)
        defer { activity = nil }

        var arguments: [String] = []
        if let selectedECID { arguments += ["--ecid", selectedECID] }
        arguments += ["restore", "-I", ipsw.url.path]

        let status = await runStep(cfgutil, arguments, terminal: true)
        if status == 0 {
            append("Restore finished. The target Mac restarts into Setup Assistant.", .success)
            notify("Restore finished", "\(ipsw.name) restored in \(jobElapsed).", success: true)
        } else if !cancelRequested {
            append("The restore failed (exit code \(status.map(String.init) ?? "?")). See the output above.", .error)
            notify("Restore failed", "\(ipsw.name) didn't restore. See the Activity Log.", success: false)
        }
        await refreshDevices()
    }

    func cancelActivity() {
        cancelRequested = true
        runner?.cancel()
        hashTask?.cancel()
        append("Cancelled.", .info)
    }

    // MARK: - Checksum and compatibility

    enum VerifyResult {
        case verified
        case mismatch(String)
        case unavailable(String)
    }

    private func verificationKey(_ ipsw: LocalIPSW) -> String {
        "\(ipsw.url.path)|\(ipsw.size)|\(Int(ipsw.modified.timeIntervalSince1970))"
    }

    func isVerified(_ ipsw: LocalIPSW) -> Bool {
        verifiedKeys.contains(verificationKey(ipsw))
    }

    /// Verify Now button: checks the selected IPSW as its own job.
    func verifySelected() async {
        guard !isBusy, let ipsw = selectedIPSW else { return }
        cancelRequested = false
        activity = .verifying(ipsw.name)
        defer { activity = nil }
        switch await verify(ipsw) {
        case .verified:
            notify("IPSW verified", "\(ipsw.name) matches Apple's SHA-256.", success: true)
        case .mismatch(let reason):
            append(reason, .error)
            notify("IPSW failed its check", reason, success: false)
        case .unavailable(let reason):
            if !cancelRequested { append(reason, .info) }
        }
    }

    /// Compares the file's size and SHA-256 with Apple's published values (from ipsw.me).
    private func verify(_ ipsw: LocalIPSW) async -> VerifyResult {
        guard let build = await build(of: ipsw) else {
            return .unavailable("Couldn't read the build number from \(ipsw.url.lastPathComponent).")
        }
        append("Looking up Apple's checksum for macOS \(build.description) on ipsw.me…", .info)
        let remote: IPSWMeFirmware
        do {
            guard let found = try await IPSWMe.macFirmware(build) else {
                return .unavailable("ipsw.me doesn't list macOS \(build.description), so its checksum can't be checked.")
            }
            remote = found
        } catch {
            return .unavailable("Couldn't reach ipsw.me (\(error.localizedDescription)).")
        }

        // A size mismatch means an incomplete or different file; no need to hash it.
        if let expected = remote.filesize, expected != ipsw.size {
            return .mismatch("\(ipsw.url.lastPathComponent) is \(ipsw.size.formatted(.byteCount(style: .file))), "
                + "but Apple's file is \(expected.formatted(.byteCount(style: .file))). It may be an incomplete download.")
        }
        guard let expectedHash = remote.sha256sum?.lowercased() else {
            return .unavailable("ipsw.me has no SHA-256 for macOS \(build.description).")
        }

        append("Checking the SHA-256 of \(ipsw.url.lastPathComponent)…", .info)
        progress = JobProgress(label: "Checking SHA-256", fraction: 0)
        let url = ipsw.url
        // The hash runs off the main actor and streams its progress back; only the newest value matters.
        let (updates, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            return try IPSWInspector.sha256(of: url) { continuation.yield($0) }
        }
        let watcher = Task {
            for await fraction in updates where isVerifying {
                progress = JobProgress(label: "Checking SHA-256", fraction: fraction)
            }
        }
        defer { watcher.cancel() }
        hashTask = task
        defer { hashTask = nil; progress = nil }
        do {
            let hash = try await task.value
            guard hash == expectedHash else {
                return .mismatch("\(ipsw.url.lastPathComponent) doesn't match Apple's SHA-256. The file is damaged or isn't the build it claims to be.")
            }
            verifiedKeys.insert(verificationKey(ipsw))
            append("SHA-256 matches Apple's for macOS \(build.description).", .success)
            return .verified
        } catch is CancellationError {
            return .unavailable("SHA-256 check cancelled.")
        } catch {
            return .unavailable("Couldn't read \(ipsw.url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Version and build of an IPSW, read once from its BuildManifest.plist.
    func build(of ipsw: LocalIPSW) async -> IPSWBuild? {
        if let cached = ipswBuilds[ipsw.id] { return cached }
        let url = ipsw.url
        let build = await Task.detached { IPSWInspector.readBuild(of: url) }.value
        if let build { ipswBuilds[ipsw.id] = build }
        return build
    }

    /// Checks with ipsw.me that Apple signs the selected IPSW for the selected target Mac.
    func checkCompatibility() async {
        guard let ipsw = selectedIPSW else {
            compatibility = .unknown("No IPSW selected.")
            return
        }
        guard let device = devices.first(where: { $0.ecid == selectedECID }) else {
            compatibility = .unknown("Connect the target in DFU mode to check that this IPSW suits it.")
            return
        }
        let model = device.deviceType
        guard IPSWMe.isModelIdentifier(model) else {
            compatibility = .unknown("cfgutil reported the model as \u{201C}\(model)\u{201D}, so it can't be looked up.")
            return
        }
        compatibility = .checking
        guard let build = await build(of: ipsw) else {
            compatibility = .unknown("Couldn't read the build number from the IPSW.")
            return
        }
        do {
            let info: IPSWMeDevice
            if let cached = deviceInfo[model] {
                info = cached
            } else {
                info = try await IPSWMe.device(model)
                deviceInfo[model] = info
                deviceNames[model] = info.name
            }
            if let firmware = info.firmwares.first(where: { $0.buildid == build.build }) {
                compatibility = firmware.signed
                    ? .signed("Apple signs macOS \(build.description) for \(info.name).")
                    : .unsigned("Apple no longer signs macOS \(build.description) for \(info.name), so the restore will fail.")
            } else {
                // ipsw.me lists newest first; the three latest signed builds are the useful suggestions.
                let signed = info.firmwares.filter(\.signed).prefix(3).map { "\($0.version) (\($0.buildid))" }
                let suggestion = signed.isEmpty ? "" : " Latest builds Apple signs for it: \(signed.joined(separator: ", "))."
                compatibility = .notListed("macOS \(build.description) isn't listed for \(info.name).\(suggestion)")
            }
        } catch {
            compatibility = .unknown("Couldn't reach ipsw.me (\(error.localizedDescription)).")
        }
    }

    // MARK: - Notifications

    private func requestNotificationPermissionOnce() {
        guard !askedForNotifications else { return }
        askedForNotifications = true
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    /// Notification plus a Dock badge when the app is in the background. Restores take a while, so you can walk away.
    private func notify(_ title: String, _ body: String, success: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Task { try? await UNUserNotificationCenter.current().add(request) }
        if !NSApp.isActive {
            NSApp.dockTile.badgeLabel = success ? "✓" : "!"
            if !success { NSApp.requestUserAttention(.criticalRequest) }
        }
    }

    func clearDockBadge() {
        NSApp.dockTile.badgeLabel = nil
    }

    // MARK: - Log and process helpers

    /// Progress lines (cfgutil and mist redraw them many times a second) update one log line in place.
    private func handleOutput(_ line: String) {
        guard let parsed = JobProgress.parse(line) else {
            append(line, .output)
            return
        }
        let label = parsed.label.isEmpty ? (activity?.title ?? "Working") : parsed.label
        let update = JobProgress(label: label, fraction: parsed.fraction)
        guard update != progress else { return }
        progress = update
        statusLine = line
        if let id = progressLogID, let index = log.lastIndex(where: { $0.id == id }) {
            log[index].text = line
        } else {
            append(line, .output)
            progressLogID = log.last?.id
        }
    }

    func append(_ text: String, _ kind: LogLine.Kind) {
        progressLogID = nil
        log.append(LogLine(text: text, kind: kind, elapsed: activityStarted.map { Date.now.timeIntervalSince($0) }))
        if log.count > 5000 { log.removeFirst(log.count - 5000) }
        if kind != .command { statusLine = text }
    }

    func clearLog() { log.removeAll() }

    func copyLog() {
        let text = log.map { line in
            let elapsed = line.elapsed.map { " +\($0.stopwatch)" } ?? ""
            return "[\(line.date.formatted(date: .omitted, time: .standard))\(elapsed)] \(line.text)"
        }
        .joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Runs one command, streaming its output into the log. Returns nil if it couldn't start.
    @discardableResult
    private func runStep(_ executable: String, _ arguments: [String], echo: String? = nil, terminal: Bool = false) async -> Int32? {
        let runner = CommandRunner()
        self.runner = runner
        defer { self.runner = nil }
        append("$ " + (echo ?? ([executable] + arguments).map { $0.contains(" ") ? $0.shellQuoted : $0 }.joined(separator: " ")), .command)

        var status: Int32?
        let started = Date.now
        do {
            for try await event in runner.stream(executable, arguments, terminal: terminal) {
                switch event {
                case .output(let line): handleOutput(line)
                case .exit(let code): status = code
                }
            }
        } catch {
            append("Couldn't run \(executable): \(error.localizedDescription)", .error)
            return nil
        }
        let took = Date.now.timeIntervalSince(started).spoken
        progress = nil
        if let status {
            append("Command finished in \(took) (exit code \(status)).", status == 0 ? .info : .error)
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
