import Foundation
import PushNotifAICore

/**
 * What this launch is relative to the last one the SDK saw: the first launch
 * of a fresh install, the first launch after an update, or neither.
 *
 * "Fresh install" means `InstallID` minted the id for this launch and could
 * read when the app was installed (see `InstallID.resolveForLaunch`), not "no
 * history found". It may still be an existing user's first launch with the
 * SDK: the install time it carries is what lets the server tell. A launch
 * that holds an install id but no stored version is not an install either.
 * A missing previous version is likewise never an update: that launch only
 * records the version, and the next change is the first one reported.
 *
 * A reinstall is an install - iOS deletes the id and the storage directory
 * with the app - which is also how the device row counts it.
 */
enum AppLaunch: Equatable {
    case installed(version: String?, installedAt: Date)
    case updated(from: String, to: String)
    case unchanged

    static func classify(
        installedAt: Date?,
        previousVersion: String?,
        currentVersion: String?
    ) -> AppLaunch {
        if let installedAt {
            return .installed(version: currentVersion, installedAt: installedAt)
        }
        guard let previousVersion, let currentVersion,
            previousVersion != currentVersion
        else { return .unchanged }
        return .updated(from: previousVersion, to: currentVersion)
    }

    /// The event to report, or nil for `.unchanged`. A function because each
    /// call mints a new event id and timestamp. `distribution` is this
    /// build's, which an install reports.
    func makeEvent(distribution: BuildDistribution) -> PushEvent? {
        switch self {
        case .installed(let version, let installedAt):
            var properties = [
                // RFC 3339 in UTC, to the second.
                LifecycleEventName.installedAtProperty: installedAt.formatted(.iso8601),
                LifecycleEventName.distributionProperty: distribution.rawValue,
            ]
            properties[LifecycleEventName.versionProperty] = version
            return PushEvent(name: LifecycleEventName.appInstalled, properties: properties)
        case .updated(let from, let to):
            return PushEvent(
                name: LifecycleEventName.appUpdated,
                properties: [
                    LifecycleEventName.previousVersionProperty: from,
                    LifecycleEventName.versionProperty: to,
                ]
            )
        case .unchanged:
            return nil
        }
    }
}

/**
 * The app version the previous launch ran, kept in the storage directory.
 *
 * Advanced on every launch whether or not lifecycle capture is on: turning
 * capture on later must not report an update from a version long gone. A
 * launch with no version leaves the stored one alone.
 */
struct AppVersionHistory {
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Classifies this launch and records its version, in one step so the
    /// same update is never reported twice.
    func recordLaunch(installedAt: Date?, currentVersion: String?) -> AppLaunch {
        let previous = try? String(contentsOf: fileURL, encoding: .utf8)
        if let currentVersion, currentVersion != previous {
            try? Data(currentVersion.utf8).write(to: fileURL, options: .atomic)
        }
        return AppLaunch.classify(
            installedAt: installedAt,
            previousVersion: previous,
            currentVersion: currentVersion
        )
    }
}
