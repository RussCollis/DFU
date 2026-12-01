import Foundation
import AppKit

/// What's installed on this Mac, found by checking the usual install locations.
nonisolated struct ToolInventory: Sendable {
    var configuratorApp: URL?
    var cfgutil: String?
    /// True when cfgutil was found only inside the app bundle (Automation Tools not installed).
    var cfgutilIsBundled = false
    var macvdmtool: String?
    var mist: String?
    var isAppleSilicon = false
    var hasDeveloperTools = false
    /// True when the root-owned macvdmtool copy and its sudoers rule are installed, so DFU needs no password.
    var dfuHelperReady = false

    /// Root-owned copy of macvdmtool that the sudoers rule allows. A copy in /usr/local/bin or Homebrew
    /// could be user-writable, which would make a passwordless rule a route to root.
    static let dfuHelperPath = "/Library/PrivilegedHelperTools/com.russcollis.DFURestore.macvdmtool"
    /// sudo ignores sudoers.d files whose names contain a dot, so this one has none.
    static let sudoersPath = "/etc/sudoers.d/dfurestore"

    var allReady: Bool {
        configuratorApp != nil && cfgutil != nil && macvdmtool != nil && mist != nil && isAppleSilicon
    }

    static let configuratorBundleID = "com.apple.configurator.ui"
    static let appStoreURL = URL(string: "macappstore://apps.apple.com/app/apple-configurator/id1037126344")!
    static let mistURL = URL(string: "https://github.com/ninxsoft/mist-cli")!
    static let mistLatestReleaseAPI = URL(string: "https://api.github.com/repos/ninxsoft/mist-cli/releases/latest")!
    static let macvdmtoolURL = URL(string: "https://github.com/AsahiLinux/macvdmtool")!
    static let guideURL = URL(string: "https://reivajpg.github.io/posts/macvdmtool")!

    static func detect() -> ToolInventory {
        let fm = FileManager.default
        var inventory = ToolInventory()

        // Apple Configurator: Launch Services first, then the two names it has shipped under.
        let candidates = ["/Applications/Apple Configurator.app", "/Applications/Apple Configurator 2.app"]
        inventory.configuratorApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: configuratorBundleID)
            ?? candidates.map(URL.init(fileURLWithPath:)).first { fm.fileExists(atPath: $0.path) }

        // "Install Automation Tools" links cfgutil into /usr/local/bin; otherwise use the copy inside the app.
        if let path = firstExecutable(["/usr/local/bin/cfgutil", "/opt/homebrew/bin/cfgutil"]) {
            inventory.cfgutil = path
        } else if let app = inventory.configuratorApp,
                  let path = firstExecutable([app.appending(path: "Contents/MacOS/cfgutil").path]) {
            inventory.cfgutil = path
            inventory.cfgutilIsBundled = true
        }

        inventory.macvdmtool = firstExecutable(["/usr/local/bin/macvdmtool", "/opt/homebrew/bin/macvdmtool",
                                                fm.homeDirectoryForCurrentUser.appending(path: "bin/macvdmtool").path])
        inventory.mist = firstExecutable(["/usr/local/bin/mist", "/opt/homebrew/bin/mist"])

        var arm64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        inventory.isAppleSilicon = sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0) == 0 && arm64 == 1

        // Building macvdmtool needs git, make and clang from Xcode or the Command Line Tools.
        let selectPath = Process()
        selectPath.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        selectPath.arguments = ["-p"]
        selectPath.standardOutput = FileHandle.nullDevice
        selectPath.standardError = FileHandle.nullDevice
        if (try? selectPath.run()) != nil {
            selectPath.waitUntilExit()
            inventory.hasDeveloperTools = selectPath.terminationStatus == 0
        }
        inventory.dfuHelperReady = isDFUHelperReady()
        return inventory
    }

    /// Ready when the root-owned helper and the sudoers rule are both installed. (`sudo -n -l` isn't used:
    /// it can ask for a password even when the rule works.) enterDFU retries setup once if sudo still refuses.
    static func isDFUHelperReady() -> Bool {
        dfuHelperProblem() == nil
    }

    /// What's missing for passwordless DFU, or nil if it's all in place.
    static func dfuHelperProblem() -> String? {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: dfuHelperPath) else { return "the macvdmtool helper isn't installed" }
        let owner = (try? fm.attributesOfItem(atPath: dfuHelperPath)[.ownerAccountID] as? NSNumber)?.intValue
        guard owner == 0 else { return "the macvdmtool helper isn't owned by root" }
        // /etc/sudoers.d can be listed by anyone, even though the rule file itself is root-only.
        guard fm.fileExists(atPath: sudoersPath) else { return "the sudoers rule isn't installed" }
        return nil
    }

    private static func firstExecutable(_ paths: [String]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

/// An .ipsw file in the chosen firmware folder.
struct LocalIPSW: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let size: Int64
    let modified: Date

    var name: String { url.deletingPathExtension().lastPathComponent }
}

/// A firmware entry from `mist list firmware --export`.
struct RemoteFirmware: Identifiable, Hashable, Decodable {
    var id: String { build }
    let name: String
    let version: String
    let build: String
    let size: Int64
    let url: String
    let date: String
    let signed: Bool
    let beta: Bool

    var dateDescription: String { String(date.prefix(10)) }
}

/// A device that cfgutil can see: a Mac in DFU or Recovery, or an iOS device.
struct ConnectedDevice: Identifiable, Hashable {
    var id: String { ecid }
    let ecid: String
    let deviceType: String
    let name: String
    let location: String
}

struct LogLine: Identifiable {
    enum Kind { case command, output, success, error, info }
    let id = UUID()
    let date = Date()
    var text: String
    let kind: Kind
    /// Seconds since the current job started, or nil when no job was running.
    var elapsed: TimeInterval?
}

extension TimeInterval {
    /// Stopwatch style for log columns and the progress bar: "4:07" or "1:02:45".
    var stopwatch: String {
        let total = Int(rounded(.down))
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
                         : String(format: "%d:%02d", minutes, seconds)
    }

    /// Readable duration for summaries: "12 min, 3 sec". Under 10 seconds keeps one decimal place.
    var spoken: String {
        if self < 10 { return String(format: "%.1f sec", self) }
        return Duration.seconds(rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }
}

enum Page: String, CaseIterable, Identifiable {
    case tools, firmware, restore, activity, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .tools: "Tools"
        case .firmware: "Firmware"
        case .restore: "DFU and Restore"
        case .activity: "Activity Log"
        case .about: "About and Credits"
        }
    }

    var symbol: String {
        switch self {
        case .tools: "wrench.and.screwdriver"
        case .firmware: "shippingbox"
        case .restore: "arrow.counterclockwise.circle"
        case .activity: "list.bullet.rectangle"
        case .about: "info.circle"
        }
    }
}

/// The long-running job currently in progress. Only one runs at a time.
enum Activity: Equatable {
    case listingFirmware
    case downloading(String)
    case enteringDFU
    case waitingForDFU
    case restoring(String)
    case verifying(String)
    case installing(String)

    var title: String {
        switch self {
        case .listingFirmware: "Fetching the firmware list…"
        case .downloading(let name): "Downloading \(name)…"
        case .enteringDFU: "Putting the target Mac into DFU mode…"
        case .waitingForDFU: "Waiting for the target Mac to appear in DFU mode…"
        case .restoring(let name): "Restoring \(name)…"
        case .verifying(let name): "Checking \(name)…"
        case .installing(let tool): "Installing \(tool)…"
        }
    }
}

/// Credits for the tools and services DFU Restore relies on. Shown on the About page, in the
/// About panel, and as website links in the Help menu.
struct Acknowledgement: Identifiable {
    struct Site: Identifiable {
        var id: String { url.absoluteString }
        let title: String
        let url: URL
    }

    var id: String { name }
    let name: String
    let author: String
    let licence: String
    let role: String
    let sites: [Site]

    static let all: [Acknowledgement] = [
        Acknowledgement(
            name: "Apple Configurator and cfgutil",
            author: "Apple Inc.",
            licence: "Apple software licence. Free from the Mac App Store.",
            role: "Lists connected devices and restores the IPSW with cfgutil restore.",
            sites: [
                Site(title: "Apple Configurator on the Mac App Store", url: URL(string: "https://apps.apple.com/app/apple-configurator/id1037126344")!),
                Site(title: "Apple Configurator User Guide", url: URL(string: "https://support.apple.com/guide/apple-configurator-mac/welcome/mac")!),
                Site(title: "How to revive or restore Mac firmware", url: URL(string: "https://support.apple.com/en-us/108900")!),
            ]),
        Acknowledgement(
            name: "macvdmtool",
            author: "The Asahi Linux Contributors. Based on ThunderboltPatcher by osy86.",
            licence: "Apache License 2.0",
            role: "Puts the target Mac into DFU mode over USB-C.",
            sites: [
                Site(title: "macvdmtool on GitHub", url: URL(string: "https://github.com/AsahiLinux/macvdmtool")!),
                Site(title: "Asahi Linux", url: URL(string: "https://asahilinux.org")!),
            ]),
        Acknowledgement(
            name: "mist-cli",
            author: "Nindi Gill (ninxsoft)",
            licence: "MIT License",
            role: "Lists and downloads macOS IPSW firmware.",
            sites: [
                Site(title: "mist-cli on GitHub", url: URL(string: "https://github.com/ninxsoft/mist-cli")!),
            ]),
        Acknowledgement(
            name: "IPSW Downloads (ipsw.me)",
            author: "ipsw.me",
            licence: "Web service",
            role: "Firmware list and signing status that mist reads.",
            sites: [
                Site(title: "ipsw.me", url: URL(string: "https://ipsw.me")!),
            ]),
        Acknowledgement(
            name: "macvdmtool and cfgutil guide",
            author: "reivajpg",
            licence: "Article",
            role: "The DFU and restore workflow this app is based on.",
            sites: [
                Site(title: "Restoring a Mac with macvdmtool", url: URL(string: "https://reivajpg.github.io/posts/macvdmtool")!),
            ]),
    ]
}

/// Whether the selected IPSW suits the target Mac, according to ipsw.me.
enum Compatibility: Equatable {
    case unknown(String)
    case checking
    case signed(String)
    case unsigned(String)
    case notListed(String)

    var message: String {
        switch self {
        case .unknown(let text), .signed(let text), .unsigned(let text), .notListed(let text): text
        case .checking: "Checking with ipsw.me…"
        }
    }

    /// Set when the restore is likely to fail.
    var warning: String? {
        switch self {
        case .unsigned(let text), .notListed(let text): text
        default: nil
        }
    }
}
