import Foundation
import CryptoKit

/// macOS version and build of an IPSW, e.g. 27.2 / 26B123.
nonisolated struct IPSWBuild: Sendable, Hashable {
    let version: String
    let build: String

    var description: String { "\(version) (\(build))" }
}

nonisolated enum IPSWInspector {
    /// Reads ProductVersion and ProductBuildVersion from BuildManifest.plist inside the IPSW (a zip),
    /// falling back to the file name ("…27.2_26B123…").
    static func readBuild(of url: URL) -> IPSWBuild? {
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", url.path, "BuildManifest.plist"]
        let pipe = Pipe()
        unzip.standardOutput = pipe
        unzip.standardError = FileHandle.nullDevice
        if (try? unzip.run()) != nil {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            unzip.waitUntilExit()
            if unzip.terminationStatus == 0,
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let version = plist["ProductVersion"] as? String,
               let build = plist["ProductBuildVersion"] as? String {
                return IPSWBuild(version: version, build: build)
            }
        }
        return buildFromFilename(url.deletingPathExtension().lastPathComponent)
    }

    static func buildFromFilename(_ name: String) -> IPSWBuild? {
        guard let match = name.firstMatch(of: #/(\d+(?:\.\d+)+)_(\d{2}[A-Z]\d{1,5}[a-z]?)/#) else { return nil }
        return IPSWBuild(version: String(match.1), build: String(match.2))
    }

    /// Streams the file through SHA-256. Checks for task cancellation between 16 MB chunks.
    static func sha256(of url: URL, progress: @Sendable (Double) -> Void) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        var hasher = SHA256()
        var done = 0
        var lastPercent = -1
        while true {
            try Task.checkCancellation()
            let chunk = try autoreleasepool { try handle.read(upToCount: 16 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            done += chunk.count
            let percent = size > 0 ? done * 100 / size : 0
            if percent != lastPercent {
                lastPercent = percent
                progress(Double(done) / Double(max(size, 1)))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Free space on the volume holding `path` (or its nearest existing parent).
    static func freeSpace(near path: String) -> (bytes: Int64, volume: String)? {
        var url = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeNameKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return (bytes, values.volumeName ?? "this volume")
    }
}

// MARK: - ipsw.me

nonisolated struct IPSWMeFirmware: Decodable, Sendable {
    let identifier: String
    let version: String
    let buildid: String
    let sha256sum: String?
    let filesize: Int64?
    let signed: Bool
}

nonisolated struct IPSWMeDevice: Decodable, Sendable {
    let name: String
    let identifier: String
    let firmwares: [IPSWMeFirmware]
}

/// The IPSW Downloads API (ipsw.me), which mist also uses.
nonisolated enum IPSWMe {
    private static let base = URL(string: "https://api.ipsw.me/v4")!

    /// Every IPSW Apple has published for one Mac model, with its signing status.
    static func device(_ identifier: String) async throws -> IPSWMeDevice {
        var components = URLComponents(url: base.appending(path: "device/\(identifier)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "type", value: "ipsw")]
        return try await fetch(components.url!)
    }

    /// The Mac IPSW for a version and build. Universal Mac IPSWs are the same file for every model they support.
    static func macFirmware(_ build: IPSWBuild) async throws -> IPSWMeFirmware? {
        let all: [IPSWMeFirmware] = try await fetch(base.appending(path: "ipsw/\(build.version)"))
        return all.first { $0.buildid == build.build && isMac($0.identifier) && $0.sha256sum != nil }
    }

    /// Mac model identifiers look like "Mac14,7", "MacBookPro18,3", "Macmini9,1" or "iMac21,1".
    static func isMac(_ identifier: String) -> Bool {
        identifier.hasPrefix("Mac") || identifier.hasPrefix("iMac")
    }

    static func isModelIdentifier(_ text: String) -> Bool {
        text.wholeMatch(of: #/[A-Za-z]+\d+,\d+/#) != nil
    }

    private static func fetch<T: Decodable>(_ url: URL) async throws -> T {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "ipsw.me returned HTTP \(http.statusCode)"])
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Progress lines

/// Progress parsed from a tool's output line.
nonisolated struct JobProgress: Equatable, Sendable {
    var label: String
    var fraction: Double

    var percent: Int { Int((fraction * 100).rounded(.down)) }

    /// cfgutil: "Step 2 of 2: Installing System [2/2] [*****>]  99%", or without the bar when it isn't on a
    /// terminal ("… [2/2] 0%"). Generic: any line ending in "NN%".
    static func parse(_ line: String) -> JobProgress? {
        if let match = line.firstMatch(of: #/^(.*?)\s*\[(\d+)\/(\d+)\](?:\s*\[[^\]]*\])?\s*(\d{1,3})%/#),
           let total = Int(match.3), total > 0, let percent = Double(match.4) {
            // The step's own percentage: "Waiting for the device" (step 1) takes seconds, so blending the
            // steps would show 50% before the install had started. The label already says "Step 2 of 2".
            return JobProgress(label: String(match.1).trimmingCharacters(in: .whitespaces), fraction: min(max(percent / 100, 0), 1))
        }
        if let match = line.firstMatch(of: #/(\d{1,3}(?:\.\d+)?)\s*%\s*\)?\s*$/#), let percent = Double(match.1), percent <= 100 {
            let label = String(line[..<match.range.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: " [](|#=*>-:."))
            return JobProgress(label: label, fraction: percent / 100)
        }
        return nil
    }
}
