import Foundation

let manager = FileManager.default
let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
try manager.createDirectory(at: root, withIntermediateDirectories: false)
defer { try? manager.removeItem(at: root) }

let path = root.appendingPathComponent("capture.png")
try Data([1]).write(to: path)
let original = CaptureFile(path)!
precondition(original.currentSize == 1)
try Data([1, 2, 3]).write(to: path)
precondition(original.currentSize == 3)
var handled = HandledCaptures()
handled.insert(original)
handled.retainPaths([path])
precondition(handled.contains(original))
try manager.moveItem(at: path, to: root.appendingPathComponent("renamed.png"))
try Data([2]).write(to: path)
let replacement = CaptureFile(path)!
precondition(original.currentSize == nil)
precondition(replacement.currentSize == 1)
precondition(!handled.contains(replacement))
handled.forgetIfStale(path)
precondition(!handled.contains(original))
handled.insert(replacement)
handled.forgetIfStale(path)
precondition(handled.contains(replacement))
handled.retainPaths([])
precondition(!handled.contains(replacement))
handled.insert(replacement)
do {
    try original.delete()
    fatalError("Deleted a replacement file")
} catch CocoaError.fileNoSuchFile {}
try CaptureFile(path)!.delete()
handled.forgetIfStale(path)
precondition(!handled.contains(replacement))
try manager.createDirectory(at: path, withIntermediateDirectories: false)
precondition(CaptureFile(path) == nil)
let link = root.appendingPathComponent("link.png")
try manager.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("renamed.png"))
precondition(CaptureFile(link) == nil)

func waitUntil(_ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(15)
    while !condition() {
        precondition(Date() < deadline, "Timed out waiting for workspace cleanup")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
}

func testWorkspace(separateRecordingFolder: Bool) throws {
    let name = "com.shotpin.test." + UUID().uuidString
    let domain = name + ".capture"
    let defaults = UserDefaults(suiteName: name)!
    let preferences = UserDefaults(suiteName: domain)!
    defer {
        defaults.removePersistentDomain(forName: name)
        preferences.removePersistentDomain(forName: domain)
    }
    let shared = root.appendingPathComponent(name, isDirectory: true)
    let destination = separateRecordingFolder ? shared.appendingPathComponent("movies") : shared
    try manager.createDirectory(at: destination, withIntermediateDirectories: true)
    preferences.set(shared.path, forKey: "location")
    if separateRecordingFolder {
        preferences.set(destination.path, forKey: "location-screenrecording")
    }
    preferences.synchronize()
    let state = root.appendingPathComponent(name + ".state", isDirectory: true)
    func launch() throws -> CaptureWorkspace {
        let session = CaptureWorkspace(appDefaults: defaults, captureDomain: domain, stateRoot: state)
        try session.begin()
        try session.activate()
        return session
    }
    var session: CaptureWorkspace? = try launch()
    let folder = session!.directory!
    preferences.synchronize()
    for key in ["location", "location-screenshot", "location-screenrecording"] {
        precondition(preferences.string(forKey: key) == folder.path)
    }
    try Data([1]).write(to: destination.appendingPathComponent("clip.mov"))
    try Data([2]).write(to: folder.appendingPathComponent("clip.mov"))
    let openMovie = folder.appendingPathComponent("busy.mov")
    try Data([3]).write(to: openMovie)
    let writer = try FileHandle(forWritingTo: openMovie)
    var done = false
    session!.end { done = true }
    waitUntil { done }
    preferences.synchronize()
    precondition(preferences.string(forKey: "location") == shared.path)
    precondition(preferences.string(forKey: "location-screenshot") == nil)
    precondition(preferences.string(forKey: "location-screenrecording") == (separateRecordingFolder ? destination.path : nil))
    precondition(manager.contents(atPath: destination.appendingPathComponent("clip.mov").path) == Data([1]))
    precondition(manager.contents(atPath: destination.appendingPathComponent("clip 2.mov").path) == Data([2]))
    precondition(manager.fileExists(atPath: openMovie.path))
    try writer.close()
    session = nil
    defaults.set(Date.distantPast, forKey: "captureWorkspace.endedAt")
    let changed = root.appendingPathComponent(name + ".changed").path
    preferences.set(changed, forKey: "location-screenrecording")
    preferences.synchronize()
    let next = try launch()
    next.cleanupStaleWorkspaces()
    waitUntil { !manager.fileExists(atPath: folder.path) }
    precondition(manager.contents(atPath: destination.appendingPathComponent("busy.mov").path) == Data([3]))
    done = false
    next.end { done = true }
    waitUntil { done }
    preferences.synchronize()
    precondition(preferences.string(forKey: "location-screenrecording") == changed)
}

try testWorkspace(separateRecordingFolder: false)
try testWorkspace(separateRecordingFolder: true)
print("ShotPin tests passed")
