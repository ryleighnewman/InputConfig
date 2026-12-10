import AppKit
import Foundation
import ServiceManagement

/// Starting at login without the main window: whether macOS started this
/// copy as a login item, and whether the person asked for no window then.
@MainActor
enum LoginLaunch {
    /// The setting. Absent or true, the window opens at login as it always
    /// has; false keeps a login launch in the menu bar.
    nonisolated static let opensWindowKey = "InputConfig.openWindowAtLogin"

    /// Whether macOS started this copy as a login item. macOS says so in
    /// the event that opens the app, so this is read while that event is
    /// the current one, as the app finishes launching.
    private(set) static var startedAtLogin = false

    /// Reads the launch event. Called from both ends of launching: the
    /// event is current at one of them.
    static func noteLaunchEvent() {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEOpenApplication,
              event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem else { return }
        startedAtLogin = true
    }

    /// True when this launch leaves the main window closed.
    static var keepsWindowClosed: Bool {
        startedAtLogin && (UserDefaults.standard.object(forKey: opensWindowKey) as? Bool) == false
    }

    /// Closes the main window of a login launch that should have none, now
    /// and as it first shows: SwiftUI may not have made it yet. Stops
    /// watching after a few seconds (by the uptime clock, which a time
    /// sync at login cannot stretch), and at once when the person opens
    /// the window from the Dock or the menu bar, so that window stays.
    static func closeWindowIfAsked() {
        guard keepsWindowClosed else { return }
        MenuBarController.mainWindow?.close()
        stopWatching()
        watchToken = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { MenuBarController.mainWindow?.close() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { stopWatching() }
    }

    /// Ends the watch: the time is up, or the person asked for the window.
    static func stopWatching() {
        if let token = watchToken { NotificationCenter.default.removeObserver(token) }
        watchToken = nil
    }

    private static var watchToken: NSObjectProtocol?

    #if DEBUG
    /// A line of the launch for the tests: tmp/loginlaunch.txt.
    static func debugNote(_ stage: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("loginlaunch.txt")
        let event = NSAppleEventManager.shared().currentAppleEvent
        let window = MenuBarController.mainWindow
        let line = "\(stage): event \(event.map { String(format: "%08x %08x prop %08x", $0.eventClass, $0.eventID, $0.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue ?? 0) } ?? "none"), at login \(startedAtLogin), keeps closed \(keepsWindowClosed), window \(window == nil ? "none" : (window!.isVisible ? "visible" : "hidden")), on screen \(window?.occlusionState.contains(.visible) == true), number \(window?.windowNumber ?? 0)\n"
        let old = stage == "willFinish" ? "" : ((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        try? (old + line).write(to: url, atomically: true, encoding: .utf8)
    }
    #endif
}

/// Wraps `SMAppService.mainApp` so the rest of the app can register or
/// unregister InputConfig as a login item with a simple toggle. Apple
/// added this API in macOS 13. The user can also turn the setting on or
/// off from System Settings > General > Login Items, and we observe that
/// state on launch.
@MainActor
final class LoginItemService: ObservableObject {
    static let shared = LoginItemService()

    @Published private(set) var isEnabled: Bool
    @Published var lastError: String?
    /// Registered, but macOS is waiting for the user to allow it in
    /// System Settings, General, Login Items. The switch used to flip back
    /// off with no word about why.
    @Published private(set) var needsApproval = false

    private init() {
        self.isEnabled = (SMAppService.mainApp.status == .enabled)
        self.needsApproval = (SMAppService.mainApp.status == .requiresApproval)
    }

    /// Open System Settings at Login Items, where the approval is given.
    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// Toggle the registration. Returns true on success, false on error.
    /// The error message is stored in `lastError` for the UI to surface.
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        lastError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            // Re-read the actual status. macOS may put us in `.requiresApproval`
            // if the user has denied background tasks, in which case the toggle
            // visually flips but the system Settings panel shows the truth.
            refresh()
            return true
        } catch {
            refresh()
            // Waiting for approval in Login Items: the hint with its button
            // says what to do, not the raw error.
            lastError = needsApproval ? nil : Self.plainMessage(for: error)
            return false
        }
    }

    /// A sentence for the errors SMAppService gives most, instead of its
    /// own wording ("The operation couldn't be completed", an error code).
    /// Registering only works from the Applications folder: anywhere else
    /// (Downloads, a disk image, a translocated copy) macOS refuses with
    /// an internal failure, a signature error, or "operation not permitted".
    private static func plainMessage(for error: Error) -> String {
        let nsError = error as NSError
        let path = Bundle.main.bundleURL.standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let outsideApplications = !path.hasPrefix("/Applications/") && !path.hasPrefix(home + "/Applications/")
        let refused = (nsError.domain == "SMAppServiceErrorDomain"
                       && [Int(kSMErrorInternalFailure), Int(kSMErrorInvalidSignature), Int(kSMErrorToolNotValid)].contains(nsError.code))
            || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EPERM))
        if outsideApplications || refused {
            return String(localized: "Move InputConfig to the Applications folder and try again.")
        }
        return error.localizedDescription
    }

    /// Refresh the in-memory status from the system. Useful to call when
    /// the Settings window reopens, in case the user toggled the setting
    /// externally.
    func refresh() {
        let status = SMAppService.mainApp.status
        isEnabled = (status == .enabled)
        needsApproval = (status == .requiresApproval)
    }
}
