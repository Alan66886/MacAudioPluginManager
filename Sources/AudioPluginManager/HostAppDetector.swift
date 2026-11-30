import AppKit
import Foundation

enum HostAppDetector {
    private static let knownBundlePrefixes: [String] = [
        "com.apple.logic",
        "com.apple.garageband",
        "com.apple.mainstage",
        "com.apple.audio.aulab",
        "com.ableton.live",
        "com.avid.protools",
        "com.steinberg.cubase",
        "com.steinberg.nuendo",
        "com.steinberg.wavelab",
        "com.presonus.studioone",
        "com.cockos.reaper",
        "com.bitwig",
        "com.image-line.flstudio",
        "com.motu.digitalperformer",
        "com.uaudio.luna",
        "org.audacityteam.audacity",
        "com.adobe.audition",
        "org.ardour",
        "com.harrisonconsoles"
    ]

    private static let knownNameKeywords: [String] = [
        "logic pro",
        "garageband",
        "mainstage",
        "au lab",
        "ableton live",
        "pro tools",
        "cubase",
        "nuendo",
        "studio one",
        "reaper",
        "bitwig",
        "fl studio",
        "digital performer",
        "audacity",
        "wavelab",
        "adobe audition",
        "ardour",
        "mixbus"
    ]

    static func runningHosts() -> [String] {
        var names = Set<String>()

        for application in NSWorkspace.shared.runningApplications {
            guard !application.isTerminated else { continue }
            guard application.activationPolicy == .regular else { continue }
            guard isKnownHost(
                bundleIdentifier: application.bundleIdentifier,
                name: application.localizedName
            ) else {
                continue
            }

            names.insert(application.localizedName ?? application.bundleIdentifier ?? "未知宿主")
        }

        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func isKnownHost(bundleIdentifier: String?, name: String?) -> Bool {
        if let bundleIdentifier {
            let normalized = bundleIdentifier.lowercased()
            if knownBundlePrefixes.contains(where: { normalized.hasPrefix($0) }) {
                return true
            }
        }

        if let name {
            let normalized = name.lowercased()
            if knownNameKeywords.contains(where: { normalized.contains($0) }) {
                return true
            }
        }

        return false
    }
}
