import Darwin
import Foundation

// MARK: - Private capture workspace

/// Redirects macOS' normal screenshot machinery into a private, per-run folder.
/// The original destination is restored when ShotPin exits, and stale state from
/// an interrupted prior run is repaired the next time ShotPin launches.
final class CaptureWorkspace {
    static let shared = CaptureWorkspace()

    enum WorkspaceError: LocalizedError {
        case alreadyRunning
        case lockFailed(String, Int32)
        case unsafeRoot(String)
        case preferencesUpdateFailed

        var errorDescription: String? {
            switch self {
            case .alreadyRunning:
                return "another ShotPin instance is already running"
            case .lockFailed(let path, let code):
                return "could not lock \(path) (errno \(code))"
            case .unsafeRoot(let path):
                return "refusing to use unsafe workspace root \(path)"
            case .preferencesUpdateFailed:
                return "could not update the macOS screenshot location"
            }
        }
    }

    private enum Key {
        static let active = "captureWorkspace.active"
        static let path = "captureWorkspace.path"
        static let token = "captureWorkspace.token"
        static let endedAt = "captureWorkspace.endedAt"
        static let previousLocation = "captureWorkspace.previousLocation"
        static let previousLocationExisted = "captureWorkspace.previousLocationExisted"
        static let previousScreenshotLocation = "captureWorkspace.previousScreenshotLocation"
        static let previousScreenshotLocationExisted = "captureWorkspace.previousScreenshotLocationExisted"
        static let previousRecordingLocation = "captureWorkspace.previousRecordingLocation"
        static let previousRecordingLocationExisted = "captureWorkspace.previousRecordingLocationExisted"
        static let staleWorkspaces = "captureWorkspace.staleWorkspaces"
    }

    private enum CapturePreference: CaseIterable {
        case legacy, screenshot, recording

        var name: String {
            switch self {
            case .legacy: return "location"
            case .screenshot: return "location-screenshot"
            case .recording: return "location-screenrecording"
            }
        }

        var savedLocationKey: String {
            switch self {
            case .legacy: return Key.previousLocation
            case .screenshot: return Key.previousScreenshotLocation
            case .recording: return Key.previousRecordingLocation
            }
        }

        var savedExistedKey: String {
            switch self {
            case .legacy: return Key.previousLocationExisted
            case .screenshot: return Key.previousScreenshotLocationExisted
            case .recording: return Key.previousRecordingLocationExisted
            }
        }
    }

    private struct StaleWorkspace {
        let path: String
        let token: String?
        let previousLocation: String?
        let previousLocationExisted: Bool
        let previousRecordingLocation: String?
        let previousRecordingLocationExisted: Bool?
        let endedAt: Date

        init(path: String,
             token: String?,
             previousLocation: String?,
             previousLocationExisted: Bool,
             previousRecordingLocation: String?,
             previousRecordingLocationExisted: Bool?,
             endedAt: Date) {
            self.path = path
            self.token = token
            self.previousLocation = previousLocation
            self.previousLocationExisted = previousLocationExisted
            self.previousRecordingLocation = previousRecordingLocation
            self.previousRecordingLocationExisted = previousRecordingLocationExisted
            self.endedAt = endedAt
        }

        init?(propertyList: [String: Any]) {
            guard let path = propertyList["path"] as? String,
                  let existed = propertyList["previousLocationExisted"] as? Bool,
                  let endedAt = propertyList["endedAt"] as? Date else { return nil }
            self.init(path: path,
                      token: propertyList["token"] as? String,
                      previousLocation: propertyList["previousLocation"] as? String,
                      previousLocationExisted: existed,
                      previousRecordingLocation: propertyList["previousRecordingLocation"] as? String,
                      previousRecordingLocationExisted: propertyList["previousRecordingLocationExisted"] as? Bool,
                      endedAt: endedAt)
        }

        var propertyList: [String: Any] {
            var value: [String: Any] = [
                "path": path,
                "previousLocationExisted": previousLocationExisted,
                "endedAt": endedAt
            ]
            if let token { value["token"] = token }
            if let previousLocation { value["previousLocation"] = previousLocation }
            if let previousRecordingLocationExisted {
                value["previousRecordingLocationExisted"] = previousRecordingLocationExisted
            }
            if let previousRecordingLocation {
                value["previousRecordingLocation"] = previousRecordingLocation
            }
            return value
        }
    }

    private let appDefaults: UserDefaults
    private let captureDomain: CFString
    private static let defaultRoot = (shotFileManager.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first
        ?? shotFileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true))
        .appendingPathComponent("ShotPin", isDirectory: true)
    private let stateRoot: URL
    private var workspaceRoot: URL {
        stateRoot.appendingPathComponent("Capture Workspaces", isDirectory: true)
    }
    private var ownershipRoot: URL {
        stateRoot.appendingPathComponent("Workspace Ownership", isDirectory: true)
    }
    private var lockDescriptor: Int32 = -1
    private var ownsSession = false
    private var sessionToken: String?
    private var staleCleanupRunning = false
    private let cleanupQueue = DispatchQueue(label: "app.shotpin.workspace-cleanup", qos: .utility)
    private let terminationCleanupQueue = DispatchQueue(
        label: "app.shotpin.termination-cleanup",
        qos: .userInitiated
    )
    private(set) var directory: URL?

    init(appDefaults: UserDefaults = .standard,
         captureDomain: String = "com.apple.screencapture",
         stateRoot: URL = CaptureWorkspace.defaultRoot) {
        self.appDefaults = appDefaults
        self.captureDomain = captureDomain as CFString
        self.stateRoot = stateRoot
    }

    deinit { releaseProcessLock() }

    func begin() throws {
        try shotFileManager.createDirectory(at: stateRoot,
                                            withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        try validateDirectory(stateRoot)
        try acquireProcessLock()

        do {
            try shotFileManager.createDirectory(at: workspaceRoot,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
            try validateDirectory(workspaceRoot)
            try shotFileManager.createDirectory(at: ownershipRoot,
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
            try validateDirectory(ownershipRoot)
            try recoverInterruptedSession()

            guard CFPreferencesAppSynchronize(captureDomain) else {
                throw WorkspaceError.preferencesUpdateFailed
            }
            // Older ShotPin releases changed only `location`. Screenshot.app can
            // retain its own destination keys pointing at a retired workspace.
            let previousLegacyLocation = usableCaptureLocation(
                currentCaptureLocation(for: .legacy), fallback: nil)
            for preference in CapturePreference.allCases {
                let location = usableCaptureLocation(currentCaptureLocation(for: preference),
                                                     fallback: previousLegacyLocation)
                savePreviousLocation(location, for: preference)
            }
            let workspace = workspaceRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let token = UUID().uuidString
            try shotFileManager.createDirectory(at: workspace,
                                                withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
            try token.write(to: ownershipMarker(for: workspace),
                            atomically: true,
                            encoding: .utf8)

            // Persist recovery information before changing the global capture setting.
            appDefaults.set(true, forKey: Key.active)
            appDefaults.set(workspace.path, forKey: Key.path)
            appDefaults.set(token, forKey: Key.token)
            guard appDefaults.synchronize() else {
                throw WorkspaceError.preferencesUpdateFailed
            }

            directory = workspace
            sessionToken = token
            ownsSession = true
        } catch {
            releaseProcessLock()
            throw error
        }
    }

    /// Activate the redirect only after the watcher is live. Captures made during
    /// startup then remain in the user's normal destination instead of entering an
    /// unwatched workspace.
    func activate() throws {
        guard ownsSession, let directory else { return }
        guard setCaptureLocations(directory.path) else {
            throw WorkspaceError.preferencesUpdateFailed
        }
    }

    /// Honor a destination change made while ShotPin is running, then resume the
    /// private redirect so subsequent captures continue to be watched. The new
    /// destination becomes the one restored at shutdown.
    func maintainRedirect() -> Bool {
        guard ownsSession, let directory else { return false }
        guard CFPreferencesAppSynchronize(captureDomain) else { return false }
        var changed = false
        for preference in CapturePreference.allCases {
            let current = currentCaptureLocation(for: preference)
            guard !locationsMatch(current, directory.path) else { continue }
            let fallback = savedPreviousLocation(for: .legacy)
            savePreviousLocation(usableCaptureLocation(current, fallback: fallback),
                                 for: preference)
            changed = true
        }
        guard changed else { return true }
        guard appDefaults.synchronize() else { return false }
        return setCaptureLocations(directory.path)
    }

    func end(completion: @escaping () -> Void) {
        guard ownsSession, let workspace = directory, let token = sessionToken else {
            DispatchQueue.main.async(execute: completion)
            return
        }
        appDefaults.set(Date(), forKey: Key.endedAt)
        let restored = restorePreviousLocations(expectedWorkspace: workspace)
        if !restored {
            NSLog("ShotPin: could not restore the screenshot destination; recovery remains active")
        }
        let destination = previousCaptureDirectory()

        // Keep the recovery record until the next launch. A writer may still
        // publish into this directory after we restore the preferences.
        terminationCleanupQueue.async { [self] in
            _ = discardWorkspace(at: workspace, token: token,
                                 destination: destination, retiring: false)
            DispatchQueue.main.async { [self] in
                finishSession()
                completion()
            }
        }
    }

    private func finishSession() {
        directory = nil
        sessionToken = nil
        ownsSession = false
        if !appDefaults.synchronize() {
            NSLog("ShotPin: could not flush workspace recovery state before exit")
        }
        // Keep the process lock until exit. A stale-cleanup callback from this
        // process must not race a new instance's recovery-state update.
    }

    private func recoverInterruptedSession() throws {
        guard appDefaults.bool(forKey: Key.active) else { return }
        if let path = appDefaults.string(forKey: Key.path) {
            let endedAt = appDefaults.object(forKey: Key.endedAt) as? Date
            guard restorePreviousLocations(expectedWorkspace: URL(fileURLWithPath: path),
                                           rememberChanges: endedAt == nil) else {
                throw WorkspaceError.preferencesUpdateFailed
            }
            enqueueStaleWorkspace(StaleWorkspace(
                path: path,
                token: appDefaults.string(forKey: Key.token),
                previousLocation: appDefaults.string(forKey: Key.previousLocation),
                previousLocationExisted: appDefaults.bool(forKey: Key.previousLocationExisted),
                previousRecordingLocation: appDefaults.string(forKey: Key.previousRecordingLocation),
                previousRecordingLocationExisted: appDefaults.object(forKey: Key.previousRecordingLocationExisted) as? Bool,
                endedAt: endedAt ?? Date()
            ))
        }
        clearRecoveryState()
    }

    func cleanupStaleWorkspaces() {
        guard !staleCleanupRunning else { return }
        let records = staleWorkspaces()
        guard !records.isEmpty else { return }
        staleCleanupRunning = true

        cleanupQueue.async { [self] in
            let remaining = records.filter { record in
                guard Date().timeIntervalSince(record.endedAt) >= 6 else { return true }
                let destination = recordingDirectory(
                    recording: record.previousRecordingLocationExisted == true ? record.previousRecordingLocation : nil,
                    shared: record.previousLocationExisted ? record.previousLocation : nil)
                return !discardWorkspace(at: URL(fileURLWithPath: record.path),
                                         token: record.token,
                                         destination: destination,
                                         retiring: true)
            }
            DispatchQueue.main.async { [self] in
                appDefaults.set(remaining.map(\.propertyList), forKey: Key.staleWorkspaces)
                if !appDefaults.synchronize() {
                    NSLog("ShotPin: could not flush the stale-workspace queue")
                }
                staleCleanupRunning = false
            }
        }
    }

    private func enqueueStaleWorkspace(_ record: StaleWorkspace) {
        var records = staleWorkspaces().filter { $0.path != record.path }
        records.append(record)
        appDefaults.set(records.map(\.propertyList), forKey: Key.staleWorkspaces)
    }

    private func staleWorkspaces() -> [StaleWorkspace] {
        (appDefaults.array(forKey: Key.staleWorkspaces) as? [[String: Any]] ?? [])
            .compactMap(StaleWorkspace.init(propertyList:))
    }

    private func validateDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw WorkspaceError.unsafeRoot(directory.path)
        }
    }

    private func acquireProcessLock() throws {
        let lockPath = stateRoot.appendingPathComponent("runtime.lock").path
        let descriptor = open(lockPath,
                              O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
                              S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw WorkspaceError.lockFailed(lockPath, errno) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw WorkspaceError.alreadyRunning }
            throw WorkspaceError.lockFailed(lockPath, code)
        }
        lockDescriptor = descriptor
    }

    private func releaseProcessLock() {
        guard lockDescriptor >= 0 else { return }
        flock(lockDescriptor, LOCK_UN)
        close(lockDescriptor)
        lockDescriptor = -1
    }

    @discardableResult
    private func restorePreviousLocations(expectedWorkspace: URL, rememberChanges: Bool = true) -> Bool {
        guard CFPreferencesAppSynchronize(captureDomain) else { return false }
        var restoredPreferences: [CapturePreference] = []
        for preference in CapturePreference.allCases {
            // Recovery records from older releases only contain the legacy key.
            guard appDefaults.object(forKey: preference.savedExistedKey) != nil else { continue }
            let current = currentCaptureLocation(for: preference)
            if !locationsMatch(current, expectedWorkspace.path) {
                // Changes after quit belong to the new session. Keep the old
                // destination for recordings that were still being written.
                guard rememberChanges else { continue }
                let fallback = savedPreviousLocation(for: .legacy)
                savePreviousLocation(usableCaptureLocation(current, fallback: fallback),
                                     for: preference)
                continue
            }
            let previous = savedPreviousLocation(for: preference)
            CFPreferencesSetAppValue(preference.name as CFString,
                                     previous as CFString?, captureDomain)
            restoredPreferences.append(preference)
        }
        guard CFPreferencesAppSynchronize(captureDomain) else { return false }
        let restored = restoredPreferences.allSatisfy {
            currentCaptureLocation(for: $0) == savedPreviousLocation(for: $0)
        }
        let saved = appDefaults.synchronize()
        return restored && saved
    }

    private func currentCaptureLocation(for preference: CapturePreference) -> String? {
        CFPreferencesCopyAppValue(preference.name as CFString, captureDomain) as? String
    }

    private func savedPreviousLocation(for preference: CapturePreference) -> String? {
        guard appDefaults.bool(forKey: preference.savedExistedKey) else { return nil }
        return appDefaults.string(forKey: preference.savedLocationKey)
    }

    private func savePreviousLocation(_ location: String?, for preference: CapturePreference) {
        appDefaults.set(location != nil, forKey: preference.savedExistedKey)
        if let location {
            appDefaults.set(location, forKey: preference.savedLocationKey)
        } else {
            appDefaults.removeObject(forKey: preference.savedLocationKey)
        }
    }

    private func usableCaptureLocation(_ location: String?, fallback: String?) -> String? {
        guard let location else { return nil }
        let url = URL(fileURLWithPath: (location as NSString).expandingTildeInPath)
            .standardizedFileURL
        let root = workspaceRoot.standardizedFileURL
        if url.deletingLastPathComponent() == root,
           UUID(uuidString: url.lastPathComponent) != nil {
            return fallback
        }
        return location
    }

    private func locationsMatch(_ lhs: String?, _ rhs: String) -> Bool {
        guard let lhs else { return false }
        let left = URL(fileURLWithPath: (lhs as NSString).expandingTildeInPath).standardizedFileURL
        let right = URL(fileURLWithPath: (rhs as NSString).expandingTildeInPath).standardizedFileURL
        return left == right
    }

    @discardableResult
    private func setCaptureLocations(_ path: String) -> Bool {
        for preference in CapturePreference.allCases {
            CFPreferencesSetAppValue(preference.name as CFString, path as CFString,
                                     captureDomain)
        }
        guard CFPreferencesAppSynchronize(captureDomain) else { return false }
        return CapturePreference.allCases.allSatisfy {
            locationsMatch(currentCaptureLocation(for: $0), path)
        }
    }

    private func ownershipMarker(for workspace: URL) -> URL {
        ownershipRoot.appendingPathComponent(workspace.lastPathComponent + ".token")
    }

    private func discardWorkspace(at workspace: URL,
                                  token: String?,
                                  destination: URL,
                                  retiring: Bool) -> Bool {
        let candidate = workspace.standardizedFileURL
        guard UUID(uuidString: candidate.lastPathComponent) != nil else {
            NSLog("ShotPin: refusing to clean unowned workspace %@", workspace.path)
            return false
        }
        if token != nil {
            let expectedRoot = workspaceRoot.standardizedFileURL
            guard candidate.deletingLastPathComponent() == expectedRoot,
                  candidate.resolvingSymlinksInPath().deletingLastPathComponent()
                    == expectedRoot.resolvingSymlinksInPath() else {
                NSLog("ShotPin: refusing to clean workspace outside the private root %@",
                      workspace.path)
                return false
            }
        } else {
            // Compatibility for recovery state written before ownership markers existed.
            let legacyRoot = shotFileManager.temporaryDirectory
                .appendingPathComponent("ShotPin", isDirectory: true)
                .standardizedFileURL
            guard candidate.deletingLastPathComponent() == legacyRoot,
                  candidate.resolvingSymlinksInPath().deletingLastPathComponent()
                    == legacyRoot.resolvingSymlinksInPath() else {
                NSLog("ShotPin: refusing to clean unowned legacy workspace %@", workspace.path)
                return false
            }
        }
        let marker = ownershipMarker(for: candidate)
        guard shotFileManager.fileExists(atPath: candidate.path) else {
            try? shotFileManager.removeItem(at: marker)
            try? shotFileManager.removeItem(at: moveJournalURL(for: candidate))
            return true
        }
        guard let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true else {
            NSLog("ShotPin: refusing to clean unsafe workspace %@", workspace.path)
            return false
        }
        if let token {
            guard let markerToken = try? String(contentsOf: marker, encoding: .utf8),
                  markerToken == token else {
                NSLog("ShotPin: refusing to clean workspace with invalid ownership marker %@",
                      workspace.path)
                return false
            }
        }
        guard var moveJournal = loadMoveJournal(for: candidate),
              let contents = try? shotFileManager.contentsOfDirectory(
            at: candidate,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        ) else { return false }

        var complete = true
        for url in contents {
            let isRecording = recordingExtensions.contains(url.pathExtension.lowercased())
            if isRecording {
                do {
                    let fileValues = try url.resourceValues(forKeys: [
                        .isRegularFileKey,
                        .isSymbolicLinkKey
                    ])
                    guard fileValues.isRegularFile == true,
                          fileValues.isSymbolicLink != true else {
                        complete = false
                        NSLog("ShotPin: refusing to preserve non-regular recording at %@", url.path)
                        continue
                    }
                    try shotFileManager.createDirectory(at: destination,
                                                        withIntermediateDirectories: true)
                    let resolvedDestination = destination.resolvingSymlinksInPath()
                        .standardizedFileURL
                    let destinationValues = try resolvedDestination.resourceValues(forKeys: [
                        .isDirectoryKey,
                        .isSymbolicLinkKey
                    ])
                    guard destinationValues.isDirectory == true,
                          destinationValues.isSymbolicLink != true,
                          !isContained(resolvedDestination, in: candidate) else {
                        complete = false
                        NSLog("ShotPin: refusing an unsafe recording directory at %@",
                              destination.path)
                        continue
                    }
                    let crossesVolumes = !sameVolume(url, resolvedDestination)
                    if isFileOpen(url) != false {
                        complete = false
                        NSLog("ShotPin: deferring open recording at %@", url.path)
                        continue
                    }
                    if crossesVolumes && !retiring {
                        complete = false
                        NSLog("ShotPin: deferring cross-volume recording move at %@", url.path)
                        continue
                    }
                    if crossesVolumes || moveJournal[url.lastPathComponent] != nil {
                        guard let target = journaledDestination(for: url,
                                                                workspace: candidate,
                                                                destination: resolvedDestination,
                                                                journal: &moveJournal) else {
                            complete = false
                            continue
                        }
                        let staging = resolvedDestination.appendingPathComponent(
                            ".shotpin-\(candidate.lastPathComponent).partial"
                        )
                        try preserveCrossVolumeRecording(at: url,
                                                       to: target,
                                                       through: staging)
                        moveJournal.removeValue(forKey: url.lastPathComponent)
                        if !persistMoveJournal(moveJournal, for: candidate) {
                            complete = false
                        }
                    } else {
                        let target = uniqueDestination(for: url.lastPathComponent,
                                                       in: resolvedDestination)
                        try shotFileManager.moveItem(at: url, to: target)
                    }
                } catch {
                    complete = false
                    NSLog("ShotPin: could not preserve recording at %@: %@",
                          url.path, error.localizedDescription)
                }
            } else {
                if let attributes = try? shotFileManager.attributesOfItem(atPath: url.path),
                   let modified = attributes[.modificationDate] as? Date,
                   Date().timeIntervalSince(modified) < 2 {
                    complete = false
                    NSLog("ShotPin: deferring cleanup of recently modified file at %@", url.path)
                    continue
                }
                if unlink(url.path) != 0 {
                    complete = false
                    let code = errno
                    NSLog("ShotPin: could not unlink workspace item at %@ (errno %d)",
                          url.path, code)
                }
            }
        }

        if complete && retiring {
            if rmdir(candidate.path) == 0 {
                try? shotFileManager.removeItem(at: marker)
                try? shotFileManager.removeItem(at: moveJournalURL(for: candidate))
            } else {
                complete = false
                NSLog("ShotPin: workspace changed during cleanup at %@", candidate.path)
            }
        }
        return complete
    }

    private func moveJournalURL(for workspace: URL) -> URL {
        ownershipRoot.appendingPathComponent(workspace.lastPathComponent + ".moves.plist")
    }

    /// A destination is committed before a cross-volume copy starts. If ShotPin
    /// stops after publishing the copy but before deleting the source, the next
    /// pass retries source removal against the same file instead of making a new
    /// uniquely named duplicate.
    private func journaledDestination(for source: URL,
                                      workspace: URL,
                                      destination: URL,
                                      journal: inout [String: String]) -> URL? {
        let key = source.lastPathComponent
        let expectedParent = destination.standardizedFileURL
        if let savedPath = journal[key] {
            let saved = URL(fileURLWithPath: savedPath).resolvingSymlinksInPath()
                .standardizedFileURL
            guard validJournalDestination(saved,
                                          for: source,
                                          workspace: workspace,
                                          destination: expectedParent,
                                          journal: journal) else {
                NSLog("ShotPin: refusing an invalid recording destination at %@", saved.path)
                return nil
            }
            return saved
        }

        let reserved = Set(journal.values.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
        })
        let target = uniqueDestination(for: key, in: expectedParent, reserved: reserved)
        guard validJournalDestination(target,
                                      for: source,
                                      workspace: workspace,
                                      destination: expectedParent,
                                      journal: journal) else {
            NSLog("ShotPin: refusing an unsafe recording destination at %@", target.path)
            return nil
        }
        journal[key] = target.path
        guard persistMoveJournal(journal, for: workspace) else {
            journal.removeValue(forKey: key)
            return nil
        }
        return target
    }

    private func validJournalDestination(_ target: URL,
                                         for source: URL,
                                         workspace: URL,
                                         destination: URL,
                                         journal: [String: String]) -> Bool {
        let normalized = target.standardizedFileURL
        let staging = destination.appendingPathComponent(
            ".shotpin-\(workspace.lastPathComponent).partial"
        ).standardizedFileURL
        guard normalized.deletingLastPathComponent() == destination,
              normalized != source.standardizedFileURL,
              normalized != staging,
              !normalized.lastPathComponent.hasPrefix("."),
              !isContained(normalized, in: workspace),
              !isContained(staging, in: workspace) else { return false }

        return !journal.contains { key, savedPath in
            key != source.lastPathComponent
                && URL(fileURLWithPath: savedPath).resolvingSymlinksInPath()
                    .standardizedFileURL == normalized
        }
    }

    private func isContained(_ candidate: URL, in directory: URL) -> Bool {
        let candidateParts = candidate.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let directoryParts = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard candidateParts.count >= directoryParts.count else { return false }
        return zip(directoryParts, candidateParts).allSatisfy(==)
    }

    private func loadMoveJournal(for workspace: URL) -> [String: String]? {
        let url = moveJournalURL(for: workspace)
        guard shotFileManager.fileExists(atPath: url.path) else { return [:] }
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey,
                                                           .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                NSLog("ShotPin: refusing an unsafe recording move journal at %@", url.path)
                return nil
            }
            let data = try Data(contentsOf: url)
            guard let value = try PropertyListSerialization.propertyList(from: data,
                                                                          format: nil)
                    as? [String: String] else {
                NSLog("ShotPin: could not read recording move journal at %@", url.path)
                return nil
            }
            return value
        } catch {
            NSLog("ShotPin: could not read recording move journal at %@: %@",
                  url.path, error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    private func persistMoveJournal(_ journal: [String: String], for workspace: URL) -> Bool {
        let url = moveJournalURL(for: workspace)
        do {
            if shotFileManager.fileExists(atPath: url.path) {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey,
                                                               .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    NSLog("ShotPin: refusing to replace an unsafe recording move journal at %@",
                          url.path)
                    return false
                }
            }
            if journal.isEmpty {
                try? shotFileManager.removeItem(at: url)
            } else {
                let data = try PropertyListSerialization.data(fromPropertyList: journal,
                                                               format: .binary,
                                                               options: 0)
                try data.write(to: url, options: .atomic)
            }
            return true
        } catch {
            NSLog("ShotPin: could not update recording move journal at %@: %@",
                  url.path, error.localizedDescription)
            return false
        }
    }

    private func preserveCrossVolumeRecording(at source: URL,
                                              to target: URL,
                                              through staging: URL) throws {
        let workspace = source.deletingLastPathComponent()
        guard target.standardizedFileURL != staging.standardizedFileURL,
              target.standardizedFileURL != source.standardizedFileURL,
              !isContained(target, in: workspace),
              !isContained(staging, in: workspace) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if shotFileManager.fileExists(atPath: target.path) {
            let values = try target.resourceValues(forKeys: [.isRegularFileKey,
                                                              .isSymbolicLinkKey])
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  sameFileIdentity(source, target) == false,
                  shotFileManager.contentsEqual(atPath: source.path,
                                                andPath: target.path),
                  isFileOpen(source) == false else {
                throw CocoaError(.fileWriteFileExists)
            }
            try shotFileManager.removeItem(at: source)
            try? shotFileManager.removeItem(at: staging)
            return
        }

        try? shotFileManager.removeItem(at: staging)
        try shotFileManager.copyItem(at: source, to: staging)
        guard isFileOpen(source) == false,
              sameFileIdentity(source, staging) == false,
              !isContained(staging, in: workspace),
              shotFileManager.contentsEqual(atPath: source.path,
                                            andPath: staging.path) else {
            try? shotFileManager.removeItem(at: staging)
            throw CocoaError(.fileReadCorruptFile)
        }
        try shotFileManager.moveItem(at: staging, to: target)
        guard sameFileIdentity(source, target) == false,
              !isContained(target, in: workspace),
              shotFileManager.contentsEqual(atPath: source.path,
                                            andPath: target.path),
              isFileOpen(source) == false else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try shotFileManager.removeItem(at: source)
    }

    private func sameFileIdentity(_ first: URL, _ second: URL) -> Bool? {
        guard let firstAttributes = try? shotFileManager.attributesOfItem(atPath: first.path),
              let secondAttributes = try? shotFileManager.attributesOfItem(atPath: second.path),
              let firstDevice = firstAttributes[.systemNumber] as? NSNumber,
              let secondDevice = secondAttributes[.systemNumber] as? NSNumber,
              let firstInode = firstAttributes[.systemFileNumber] as? NSNumber,
              let secondInode = secondAttributes[.systemFileNumber] as? NSNumber else {
            return nil
        }
        return firstDevice == secondDevice && firstInode == secondInode
    }

    private func sameVolume(_ file: URL, _ directory: URL) -> Bool {
        guard let fileDevice = (try? shotFileManager.attributesOfItem(atPath: file.path))?[.systemNumber]
                as? NSNumber,
              let directoryDevice = (try? shotFileManager.attributesOfItem(atPath: directory.path))?[.systemNumber]
                as? NSNumber else { return false }
        return fileDevice == directoryDevice
    }

    private func previousCaptureDirectory() -> URL {
        recordingDirectory(recording: savedPreviousLocation(for: .recording),
                           shared: savedPreviousLocation(for: .legacy))
    }

    private func recordingDirectory(recording: String?, shared: String?) -> URL {
        if let path = [recording, shared].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        return shotFileManager.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
    }

    private func uniqueDestination(for name: String,
                                   in directory: URL,
                                   reserved: Set<String> = []) -> URL {
        let original = directory.appendingPathComponent(name)
        guard shotFileManager.fileExists(atPath: original.path)
                || reserved.contains(original.standardizedFileURL.path) else { return original }
        let source = URL(fileURLWithPath: name)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        for index in 2...10_000 {
            let candidateName = ext.isEmpty ? "\(stem) \(index)" : "\(stem) \(index).\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if !shotFileManager.fileExists(atPath: candidate.path),
               !reserved.contains(candidate.standardizedFileURL.path) { return candidate }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(name)")
    }

    private func clearRecoveryState() {
        appDefaults.removeObject(forKey: Key.active)
        appDefaults.removeObject(forKey: Key.path)
        appDefaults.removeObject(forKey: Key.token)
        appDefaults.removeObject(forKey: Key.endedAt)
        for preference in CapturePreference.allCases {
            appDefaults.removeObject(forKey: preference.savedLocationKey)
            appDefaults.removeObject(forKey: preference.savedExistedKey)
        }
    }
}
