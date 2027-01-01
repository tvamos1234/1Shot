// Makes macOS save screenshots the moment they are taken, so that 1Shot can list them right away.
//
// Why this is needed
// - After a screenshot, macOS shows a floating thumbnail in the corner of the screen for about 5 seconds. Only
//   when that disappears is the file saved. Until then there is no file that 1Shot could find, however quickly
//   it reacts, so the thumbnail has to be off for screenshots to appear at once.
// - This is the same setting as Options > Show Floating Thumbnail in the Shift-Cmd-5 toolbar.
//
// How it works
// - The setting is changed once, the first time this version of the app runs. After that it is only changed from
//   the menu, so a user who turns the thumbnail on again in macOS isn't overruled at every launch.
// - The macOS setting itself is the only record of whether this is on, so the menu can't disagree with it.
import Foundation

enum InstantScreenshots {
    private static let domain = "com.apple.screencapture" as CFString
    private static let key = "show-thumbnail" as CFString
    /// In our own settings: whether the first launch has been handled.
    private static let configuredKey = "instantScreenshotsConfigured"

    enum SettingError: LocalizedError {
        case managed, notSaved
        var errorDescription: String? {
            switch self {
            case .managed: return "The screenshot thumbnail setting is managed by your organization."
            case .notSaved: return "The screenshot thumbnail setting couldn't be changed. Try Options in the Shift-Command-5 toolbar."
            }
        }
    }

    /// Whether macOS saves screenshots right away, i.e. without showing the floating thumbnail first.
    static var isOn: Bool {
        CFPreferencesAppSynchronize(domain)      // it may have been changed outside the app
        var exists: DarwinBoolean = false
        let showsThumbnail = CFPreferencesGetAppBooleanValue(key, domain, &exists)
        return exists.boolValue && !showsThumbnail      // macOS shows the thumbnail if nothing is set
    }

    static func set(_ on: Bool) throws {
        guard on != isOn else { return }
        guard !CFPreferencesAppValueIsForced(key, domain) else { throw SettingError.managed }
        // Removing the value, rather than storing true, brings back the macOS default
        CFPreferencesSetAppValue(key, on ? kCFBooleanFalse : nil, domain)
        guard CFPreferencesAppSynchronize(domain), isOn == on else { throw SettingError.notSaved }
    }

    /// Turns it on the first time the app runs. If that fails, it is tried again at the next launch.
    static func turnOnAtFirstLaunch() throws {
        guard !UserDefaults.standard.bool(forKey: configuredKey) else { return }
        try set(true)
        UserDefaults.standard.set(true, forKey: configuredKey)
    }
}
