import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            Sidebar()
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch model.page {
                        case .tools: ToolsPage()
                        case .firmware: FirmwarePage()
                        case .restore: RestorePage()
                        case .activity: ActivityPage()
                        case .about: AboutPage()
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let activity = model.activity {
                    ActivityBar(activity: activity)
                }
            }
            .background(Theme.content)
        }
        .frame(minWidth: 960, minHeight: 640)
        .task { await model.checkTools() }
        .task { await model.watchDevices() }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image("Logo")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("DFU Restore").font(.system(size: 15, weight: .semibold))
                    Text("Version \(model.version)")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.sidebarDimText)
                }
            }
            .foregroundStyle(Theme.sidebarText)
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            heading("Setup")
            item(.tools, badge: model.toolsChecked && !model.tools.allReady)
            heading("Workflow")
            item(.firmware, badge: model.localFirmware.isEmpty)
            item(.restore, badge: false)
            heading("History")
            item(.activity, badge: false)
            heading("Help")
            item(.about, badge: false)

            Spacer()
            Text("© 2026 Russell Collis")
                .font(.system(size: 11))
                .foregroundStyle(Theme.sidebarDimText)
                .padding(12)
        }
        // Clears the traffic-light buttons, which sit over the sidebar now the title bar is hidden.
        .padding(.top, 44)
        .frame(width: 220)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
        .ignoresSafeArea()
    }

    private func heading(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Theme.sidebarHeading)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 2)
    }

    private func item(_ page: Page, badge: Bool) -> some View {
        Button {
            model.page = page
        } label: {
            HStack(spacing: 8) {
                Image(systemName: page.symbol).frame(width: 18)
                Text(page.title)
                Spacer()
                if badge {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Theme.updateOrange)
                        .accessibilityLabel("Needs attention")
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.sidebarText)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6).fill(model.page == page ? Theme.sidebarSelected : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .accessibilityAddTraits(model.page == page ? .isSelected : [])
    }
}

/// Bottom bar shown while a job is running, with its latest output line and a Cancel button.
private struct ActivityBar: View {
    @Environment(AppModel.self) private var model
    let activity: Activity

    var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(Theme.border)
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text(activity.title).font(.system(size: 13, weight: .semibold))
                    Text(model.statusLine)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("Show Log") { model.page = .activity }.buttonStyle(.panel)
                Button("Cancel") { model.cancelActivity() }.buttonStyle(.panelDestructive)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 10)
            .background(Theme.panel)
        }
    }
}

// MARK: - Tools

private struct ToolsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tools = model.tools
        let checks = [tools.configuratorApp != nil, tools.cfgutil != nil, tools.macvdmtool != nil, tools.mist != nil, tools.isAppleSilicon]
        let ready = checks.filter { $0 }.count

        PageHeader(title: "Tools", subtitle: "DFU Restore uses Apple Configurator's cfgutil, macvdmtool and mist. Check they're all installed.") {
            Button("Check Again") { Task { await model.checkTools() } }.buttonStyle(.panel)
        }

        ChipRow {
            StatChip(symbol: "checkmark.circle.fill", count: ready, label: "Ready", tint: Theme.green)
            StatChip(symbol: "xmark.circle.fill", count: checks.count - ready, label: "Missing", tint: Theme.red)
        }

        Panel("Required tools") {
            VStack(spacing: 0) {
                ToolRow(name: "Apple Configurator",
                        purpose: "Apple's app. Provides cfgutil and the device restore service.",
                        path: tools.configuratorApp?.path) {
                    if tools.configuratorApp == nil {
                        Button("Get from the App Store") { model.openAppStore() }.buttonStyle(.panelPrimary)
                    } else {
                        Button("Open") { model.openConfigurator() }.buttonStyle(.panel)
                    }
                }
                Divider().overlay(Theme.border)
                ToolRow(name: "cfgutil",
                        purpose: tools.cfgutilIsBundled
                            ? "Using the copy inside Apple Configurator. To add it to your PATH, choose Apple Configurator > Install Automation Tools."
                            : "Lists devices and restores the IPSW (cfgutil restore -I).",
                        path: tools.cfgutil) {
                    if tools.cfgutil == nil {
                        Button("Install Automation Tools…") { model.openConfigurator() }
                            .buttonStyle(.panel)
                            .disabled(tools.configuratorApp == nil)
                            .help("In Apple Configurator, choose Apple Configurator > Install Automation Tools.")
                    }
                }
                Divider().overlay(Theme.border)
                ToolRow(name: "macvdmtool",
                        purpose: "Puts the connected Mac into DFU mode over USB-C (sudo macvdmtool dfu).",
                        path: tools.macvdmtool) {
                    Link("GitHub", destination: ToolInventory.macvdmtoolURL).foregroundStyle(Theme.link)
                    if tools.macvdmtool == nil {
                        Button("Build and Install") { Task { await model.installMacvdmtool() } }
                            .buttonStyle(.panel)
                            .disabled(model.isBusy)
                            .help(tools.hasDeveloperTools ? "Clones and builds macvdmtool, then installs it in /usr/local/bin."
                                                          : "Needs the Command Line Tools. Clicking this installs them first.")
                    }
                }
                Divider().overlay(Theme.border)
                ToolRow(name: "Passwordless DFU",
                        purpose: tools.dfuHelperReady
                            ? "Set up. DFU mode runs without a password through a root-owned copy of macvdmtool and a sudoers rule for your account."
                            : "Optional. Enter your password once so DFU mode never asks again.",
                        path: tools.dfuHelperReady ? ToolInventory.sudoersPath : nil,
                        missingText: "Not set up") {
                    if tools.dfuHelperReady {
                        Button("Remove") { Task { await model.removePasswordlessDFU() } }
                            .buttonStyle(.panelDestructive)
                            .disabled(model.isBusy)
                    } else {
                        Button("Set Up…") { Task { await model.setUpPasswordlessDFU() } }
                            .buttonStyle(.panel)
                            .disabled(model.isBusy || tools.macvdmtool == nil)
                    }
                }
                Divider().overlay(Theme.border)
                ToolRow(name: "mist",
                        purpose: "Downloads macOS IPSW firmware from Apple.",
                        path: tools.mist) {
                    Link("GitHub", destination: ToolInventory.mistURL).foregroundStyle(Theme.link)
                    if tools.mist == nil {
                        Button("Download Installer") { Task { await model.installMist() } }
                            .buttonStyle(.panel)
                            .disabled(model.isBusy)
                    }
                }
            }
        }

        Panel("This Mac", footer: "macvdmtool and cfgutil DFU restores need two Apple silicon Macs joined by a USB-C cable in the DFU port at both ends.") {
            FieldRows(rows: [
                ("Processor", tools.isAppleSilicon ? "Apple silicon" : "Intel. macvdmtool needs an Apple silicon host."),
                ("Developer tools", tools.hasDeveloperTools ? "Installed" : "Not installed. Only needed to build macvdmtool."),
            ], valueColor: ["Processor": tools.isAppleSilicon ? Theme.green : Theme.red])
        }

        HStack {
            Link("Read the macvdmtool and cfgutil guide", destination: ToolInventory.guideURL)
                .foregroundStyle(Theme.link)
                .font(.system(size: 13))
            Spacer()
        }
    }
}

private struct ToolRow<Actions: View>: View {
    let name: String
    let purpose: String
    let path: String?
    var missingText = "Not found"
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text(name).font(.system(size: 13, weight: .semibold))
                    if path != nil {
                        StatusLabel(text: "Installed", symbol: "checkmark.circle.fill", color: Theme.green)
                    } else {
                        StatusLabel(text: missingText, symbol: "xmark.circle.fill", color: Theme.red)
                    }
                }
                Text(purpose).font(.system(size: 12)).foregroundStyle(.secondary)
                if let path {
                    Text(path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 10) { actions() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - Firmware

private struct FirmwarePage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model

        PageHeader(title: "Firmware", subtitle: "Choose the macOS IPSW to restore, or download one with mist.") {
            Button("Rescan Folder") { model.scanFolder() }.buttonStyle(.panel)
            if !model.showDownloadPanel {
                Button("Download Firmware…") { model.showDownloadPanel = true }.buttonStyle(.panel)
            }
        }

        Panel("IPSW folder") {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").foregroundStyle(Theme.navy)
                Text(model.ipswFolder)
                    .font(.system(size: 13, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { model.chooseFolder() }.buttonStyle(.panel)
                Button("Show in Finder") { model.revealFolder() }
                    .buttonStyle(.panel)
                    .disabled(!FileManager.default.fileExists(atPath: model.ipswFolder))
            }
            .padding(16)
        }

        Panel("Local firmware", detail: "\(model.localFirmware.count)") {
            if model.localFirmware.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "shippingbox").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text("No IPSW files in this folder").font(.system(size: 14, weight: .semibold))
                    Text("Download one with mist below, or choose another folder.")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(28)
            } else {
                Table(model.localFirmware, selection: $model.selectedIPSWPath) {
                    TableColumn("Name") { ipsw in
                        Label {
                            Text(ipsw.name).font(.system(size: 13, weight: .medium))
                        } icon: {
                            Image(systemName: ipsw.id == model.selectedIPSWPath ? "checkmark.circle.fill" : "doc")
                                .foregroundStyle(ipsw.id == model.selectedIPSWPath ? Theme.green : .secondary)
                        }
                    }
                    TableColumn("Size") { ipsw in
                        Text(ipsw.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                    }
                    .width(90)
                    TableColumn("Modified") { ipsw in
                        Text(ipsw.modified.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                    .width(170)
                }
                .tableStyle(.inset)
                .alternatingRowBackgrounds(.disabled)
                .frame(height: min(CGFloat(model.localFirmware.count) * 28 + 32, 240))
            }
        }

        if model.showDownloadPanel {
            DownloadPanel()
        }

        HStack {
            Spacer()
            Button("Continue to DFU and Restore") { model.page = .restore }
                .buttonStyle(.panelPrimary)
                .disabled(model.selectedIPSW == nil)
        }
    }
}

private struct DownloadPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let firmware = model.visibleRemoteFirmware

        Panel("Download with mist", footer: "Files are saved to the IPSW folder as \"Install <name> <version>_<build>.ipsw\".") {
            Toggle("Show betas", isOn: $model.includeBetas).toggleStyle(.checkbox)
            Toggle("Signed only", isOn: $model.signedOnly)
                .toggleStyle(.checkbox)
                .help("Apple only allows restoring firmware it's still signing.")
            Button(model.remoteFirmware.isEmpty ? "Load List" : "Reload") { Task { await model.loadRemoteFirmware() } }
                .buttonStyle(.panel)
                .disabled(model.isBusy || model.tools.mist == nil)
        } content: {
            if model.tools.mist == nil {
                HStack {
                    StatusLabel(text: "mist isn't installed.", symbol: "xmark.circle.fill", color: Theme.red)
                    Spacer()
                    Button("Go to Tools") { model.page = .tools }.buttonStyle(.panel)
                }
                .padding(16)
            } else if model.remoteFirmware.isEmpty {
                Text(model.activity == .listingFirmware ? "Asking mist for the firmware list…" : "Click Load List to see the firmware mist can download.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(24)
            } else {
                Table(firmware, selection: $model.selectedRemoteBuild) {
                    TableColumn("Name") { item in
                        Text(item.name).font(.system(size: 13, weight: .medium))
                    }
                    TableColumn("Version") { item in Text(item.version) }.width(80)
                    TableColumn("Build") { item in
                        Text(item.build).font(.system(size: 12, design: .monospaced))
                    }
                    .width(80)
                    TableColumn("Size") { item in
                        Text(item.size.formatted(.byteCount(style: .file))).foregroundStyle(.secondary)
                    }
                    .width(80)
                    TableColumn("Released") { item in Text(item.dateDescription).foregroundStyle(.secondary) }.width(90)
                    TableColumn("Status") { item in
                        if item.signed {
                            StatusLabel(text: "Signed", symbol: "checkmark.seal.fill", color: Theme.green)
                        } else {
                            StatusLabel(text: "Not signed", symbol: "xmark.seal", color: Theme.grey)
                        }
                    }
                    .width(100)
                }
                .tableStyle(.inset)
                .alternatingRowBackgrounds(.disabled)
                .frame(height: 260)

                Divider().overlay(Theme.border)
                HStack {
                    Spacer()
                    Button("Download Selected") { Task { await model.downloadSelectedFirmware() } }
                        .buttonStyle(.panel)
                        .disabled(model.isBusy || !firmware.contains { $0.build == model.selectedRemoteBuild })
                }
                .padding(12)
            }
        }
        .task {
            if model.remoteFirmware.isEmpty, model.tools.mist != nil { await model.loadRemoteFirmware() }
        }
    }
}

// MARK: - DFU and restore

private struct RestorePage: View {
    @Environment(AppModel.self) private var model
    @State private var confirmDFU = false

    var body: some View {
        @Bindable var model = model
        let tools = model.tools
        let inDFU = !model.devices.isEmpty

        PageHeader(title: "DFU and Restore", subtitle: "Put the connected Mac into DFU mode, then install the selected macOS.") {
            Button("Refresh Devices") { Task { await model.refreshDevices() } }
                .buttonStyle(.panel)
                .disabled(tools.cfgutil == nil || model.isRestoring)
        }

        if !tools.allReady, model.toolsChecked {
            Panel {
                HStack {
                    StatusLabel(text: "Some tools are missing.", symbol: "exclamationmark.triangle.fill", color: Theme.orange)
                    Spacer()
                    Button("Go to Tools") { model.page = .tools }.buttonStyle(.panel)
                }
                .padding(16)
            }
        }

        Panel("Firmware") {
            if model.selectedIPSW == nil {
                Button("Choose Firmware…") { model.page = .firmware }.buttonStyle(.panel)
            } else {
                Button("Change…") { model.page = .firmware }.buttonStyle(.panel)
            }
        } content: {
            if let ipsw = model.selectedIPSW {
                FieldRows(rows: [
                    ("IPSW", ipsw.url.lastPathComponent),
                    ("Folder", ipsw.url.deletingLastPathComponent().path),
                    ("Size", ipsw.size.formatted(.byteCount(style: .file))),
                ], monospaced: ["Folder"])
            } else {
                StatusLabel(text: "No firmware selected.", symbol: "xmark.circle.fill", color: Theme.red)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }

        Panel("1. Connect", footer: "DFU port: the rear port on MacBook Air and 13-inch MacBook Pro, the port next to MagSafe on 14- and 16-inch MacBook Pro, and the port nearest the power plug on Mac mini. Help > How to revive or restore Mac firmware lists every model.") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Connect the target Mac to this Mac through the DFU port on both ends.")
                Text("Keep the target Mac powered on. macvdmtool reboots it into DFU mode.")
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 13))
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        Panel("2. Enter DFU mode") {
            Button("Enter DFU Mode…") { confirmDFU = true }
                .buttonStyle(.panel)
                .disabled(model.isBusy || tools.macvdmtool == nil || !tools.isAppleSilicon)
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                if model.devices.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(tools.cfgutil == nil
                             ? "cfgutil isn't installed, so connected devices can't be listed."
                             : "Waiting for a device in DFU mode. Checks every 3 seconds.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                } else {
                    Table(model.devices, selection: $model.selectedECID) {
                        TableColumn("Device") { device in
                            Label {
                                Text(device.name.isEmpty ? device.deviceType : device.name)
                                    .font(.system(size: 13, weight: .medium))
                            } icon: {
                                Image(systemName: "laptopcomputer").foregroundStyle(Theme.navy)
                            }
                        }
                        TableColumn("Type") { device in Text(device.deviceType) }.width(140)
                        TableColumn("ECID") { device in
                            Text(device.ecid).font(.system(size: 12, design: .monospaced))
                        }
                        .width(170)
                        TableColumn("Status") { _ in
                            StatusLabel(text: "Ready to restore", symbol: "checkmark.circle.fill", color: Theme.green)
                        }
                        .width(140)
                    }
                    .tableStyle(.inset)
                    .alternatingRowBackgrounds(.disabled)
                    .frame(height: CGFloat(model.devices.count) * 28 + 32)
                }
                if let error = model.deviceError {
                    StatusLabel(text: error, symbol: "exclamationmark.triangle.fill", color: Theme.orange)
                        .padding([.horizontal, .bottom], 16)
                }
            }
        }

        Panel("3. Restore", footer: "Runs cfgutil restore -I with the selected IPSW. The target Mac is erased and restarts into Setup Assistant.") {
            VStack(alignment: .leading, spacing: 12) {
                if inDFU {
                    StatusLabel(text: "Target in DFU mode", symbol: "checkmark.circle.fill", color: Theme.green)
                } else {
                    StatusLabel(text: "No device in DFU mode yet. cfgutil will wait for one.", symbol: "clock", color: Theme.grey)
                }
                HStack {
                    Spacer()
                    if model.isRestoring {
                        Button("Stop Restore") { model.cancelActivity() }.buttonStyle(.panelDestructive)
                    }
                    Button("Restore macOS…") { model.confirmRestore = true }
                        .buttonStyle(.panelPrimary)
                        .disabled(model.isBusy || tools.cfgutil == nil || model.selectedIPSW == nil
                                  || (model.devices.count > 1 && model.selectedECID == nil))
                }
            }
            .padding(16)
        }

        LogPreview()

        .alert("Put the connected Mac into DFU mode?", isPresented: $confirmDFU) {
            Button("Enter DFU Mode") { Task { await model.enterDFU() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The Mac connected to this Mac's DFU port restarts at once, and any unsaved work on it is lost."
                 + (model.tools.dfuHelperReady ? "" : " You'll be asked for an administrator password this once."))
        }
        .alert("Erase and restore the target Mac?", isPresented: $model.confirmRestore) {
            Button("Erase and Restore", role: .destructive) { Task { await model.restore() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(model.selectedECID.map { "Device \($0)" } ?? "The device in DFU mode") is erased and gets \(model.selectedIPSW?.name ?? "the selected firmware"). This can't be undone.")
        }
    }
}

// MARK: - Log

/// The last few log lines, shown under the restore steps.
private struct LogPreview: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Panel("Output") {
            Button("Full Log") { model.page = .activity }.buttonStyle(.panel)
        } content: {
            LogLines(lines: Array(model.log.suffix(12)), autoScroll: false)
                .frame(minHeight: 60)
        }
    }
}

private struct ActivityPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        PageHeader(title: "Activity Log", subtitle: "Output from every command DFU Restore has run in this session.") {
            Button("Copy") { model.copyLog() }.buttonStyle(.panel).disabled(model.log.isEmpty)
            Button("Clear") { model.clearLog() }.buttonStyle(.panelDestructive).disabled(model.log.isEmpty || model.isBusy)
        }
        Panel {
            LogLines(lines: model.log, autoScroll: true)
                .frame(minHeight: 420)
        }
    }
}

private struct LogLines: View {
    let lines: [LogLine]
    let autoScroll: Bool

    var body: some View {
        if lines.isEmpty {
            Text("Nothing yet.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        } else if autoScroll {
            ScrollViewReader { proxy in
                ScrollView {
                    content
                }
                .frame(height: 420)
                .onChange(of: lines.last?.id) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        } else {
            content
        }
    }

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(line.date.formatted(date: .omitted, time: .standard))
                        .foregroundStyle(.tertiary)
                    Image(systemName: symbol(for: line.kind))
                        .foregroundStyle(color(for: line.kind))
                        .frame(width: 12)
                    Text(line.text)
                        .foregroundStyle(line.kind == .output ? .primary : color(for: line.kind))
                        .textSelection(.enabled)
                }
                .font(.system(size: 11, design: .monospaced))
                .id(line.id)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(for kind: LogLine.Kind) -> String {
        switch kind {
        case .command: "chevron.right"
        case .output: "minus"
        case .success: "checkmark.circle.fill"
        case .error: "xmark.circle.fill"
        case .info: "info.circle"
        }
    }

    private func color(for kind: LogLine.Kind) -> Color {
        switch kind {
        case .command: Theme.navy
        case .output: Theme.grey
        case .success: Theme.green
        case .error: Theme.red
        case .info: Theme.blue
        }
    }
}

#Preview {
    ContentView()
        .environment(AppModel())
}

// MARK: - About and credits

private struct AboutPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        PageHeader(title: "About and Credits", subtitle: "DFU Restore is built on these tools and services. Thanks to their authors.") {
            EmptyView()
        }

        Panel {
            HStack(spacing: 16) {
                Image("Logo")
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("DFU Restore").font(.system(size: 18, weight: .semibold))
                    Text("Version \(model.version)").foregroundStyle(.secondary)
                    Text("Copyright © 2026 Russell Collis. MIT License.").foregroundStyle(.secondary)
                }
                .font(.system(size: 13))
                Spacer()
            }
            .padding(16)
        }

        Panel("Acknowledgements", detail: "\(Acknowledgement.all.count)") {
            VStack(spacing: 0) {
                ForEach(Acknowledgement.all) { item in
                    if item.id != Acknowledgement.all.first?.id {
                        Divider().overlay(Theme.border)
                    }
                    AcknowledgementRow(item: item)
                }
            }
        }
    }
}

private struct AcknowledgementRow: View {
    let item: Acknowledgement

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.system(size: 13, weight: .semibold))
                Text(item.role).font(.system(size: 12))
                Text(item.author).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(item.licence)
                .font(.system(size: 12))
                .foregroundStyle(Theme.grey)
                .frame(width: 170, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(item.sites) { site in
                    Link(site.title, destination: site.url)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.link)
                }
            }
            .frame(width: 250, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
