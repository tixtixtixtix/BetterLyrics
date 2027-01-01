import Foundation
import IOKit.ps

/// Selects when Better Lyrics applies its low-power adjustments.
enum LowPowerActivation: String, CaseIterable {
    case always
    case never
    case followDroppy
    case followMacOS

    var title: String {
        switch self {
        case .always: "Always"
        case .never: "Never"
        case .followDroppy: "Follow Droppy"
        case .followMacOS: "Follow macOS"
        }
    }

    var icon: String {
        switch self {
        case .always: "bolt.circle"
        case .never: "nosign"
        case .followDroppy: "battery.25percent"
        case .followMacOS: "laptopcomputer"
        }
    }

    static func droppyModeIsActive(setting: String, macOSLowPower: Bool, onBattery: Bool, charge: Double?) -> Bool {
        switch setting {
        case "always": true
        case "onBattery": onBattery
        case "automatic": macOSLowPower || (onBattery && (charge.map { $0 <= 20 } ?? false))
        default: false
        }
    }

    /// Read only the running host's preference, just like its thin timeline preference.
    /// Current Droppy broadcasts changes but does not publish the resulting state in DroppyKit.
    static func isDroppyLowBatteryModeActive(macOSLowPower: Bool) -> Bool {
        let stored = CFPreferencesCopyAppValue("lowBatteryMode" as CFString, kCFPreferencesCurrentApplication) as? String
        let setting = stored ?? (Bundle.main.bundleIdentifier == "iordv.Droppy" ? "automatic" : "off")
        guard setting == "onBattery" || setting == "automatic" else {
            return droppyModeIsActive(setting: setting, macOSLowPower: macOSLowPower, onBattery: false, charge: nil)
        }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return droppyModeIsActive(setting: setting, macOSLowPower: macOSLowPower, onBattery: false, charge: nil)
        }
        let onBattery = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPSBatteryPowerValue
        if setting == "onBattery" || !onBattery || macOSLowPower {
            return droppyModeIsActive(setting: setting, macOSLowPower: macOSLowPower, onBattery: onBattery, charge: nil)
        }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let charge = sources.lazy.compactMap { source -> Double? in
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Double,
                  let max = description[kIOPSMaxCapacityKey] as? Double, max > 0 else { return nil }
            // Droppy uses a whole-number percentage for its 20% threshold.
            return (current / max * 100).rounded()
        }.first
        return droppyModeIsActive(setting: setting, macOSLowPower: macOSLowPower, onBattery: onBattery, charge: charge)
    }
}

/// Adjustments applied only while the selected low-power policy is active.
enum LowPowerOption: String, CaseIterable, Identifiable {
    case presetWaveform
    case sharpLyrics
    case noLyricGlow
    case sentenceLyrics
    case staticArtwork
    case stillInstrumentalDots
    case slowerTimeline

    var id: String { rawValue }
    var preferenceKey: String { "lowPower.\(rawValue)" }

    var title: String {
        switch self {
        case .presetWaveform: "Use a preset waveform"
        case .sharpLyrics: "Remove lyric blur"
        case .noLyricGlow: "Remove lyric glow"
        case .sentenceLyrics: "Highlight full lines"
        case .staticArtwork: "Use still album artwork"
        case .stillInstrumentalDots: "Keep instrumental dots still"
        case .slowerTimeline: "Update the timeline less often"
        }
    }

    var subtitle: String {
        switch self {
        case .presetWaveform: "Show a fixed waveform without capturing audio."
        case .sharpLyrics: "Keep every line sharp while dimming inactive lyrics."
        case .noLyricGlow: "Keep the lift of held words without their glow."
        case .sentenceLyrics: "Highlight each synced line together instead of sweeping through words."
        case .staticArtwork: "Show the cover image instead of looping video."
        case .stillInstrumentalDots: "Show interlude markers without pulsing."
        case .slowerTimeline: "Refresh playback progress once a second instead of four times."
        }
    }
}
