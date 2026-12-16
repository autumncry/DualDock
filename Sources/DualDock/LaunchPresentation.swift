import Foundation

extension Notification.Name {
    static let showDualDockOnboarding = Notification.Name("DualDock.showOnboarding")
}

enum LaunchPresentation: Equatable {
    case background, settings, onboarding

    static func isNewInstallation(in directory: URL) -> Bool {
        !FileManager.default.fileExists(atPath: directory.appendingPathComponent("configuration.json").path)
    }

    init(firstLaunch: Bool, settingsRequested: Bool, hasStartupIssue: Bool) {
        if settingsRequested || hasStartupIssue {
            self = .settings
        } else {
            self = firstLaunch ? .onboarding : .background
        }
    }
}
