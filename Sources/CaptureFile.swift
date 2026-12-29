import Darwin
import Foundation

let screenshotExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif", "pdf"]
let recordingExtensions: Set<String> = ["mov", "mp4"]
let watchedExtensions = screenshotExtensions.union(recordingExtensions)
let shotFileManager = Foundation.FileManager()

/// `screencaptureui` creates a movie before it has finished writing it. Size
/// stability alone can therefore mistake a quiet interval for a completed
/// recording, so require the writer to have closed the file before pinning it.
func isFileOpen(_ url: URL) -> Bool? {
    let process = Process()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    process.arguments = ["-t", url.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    let errorData: Data
    do {
        try process.run()
        errorData = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
    } catch {
        return nil
    }
    if process.terminationStatus == 0 { return true }
    if process.terminationStatus == 1 && errorData.isEmpty { return false }
    return nil
}

/// A pathname can be reused while a previous capture is still pinned.
struct CaptureFile: Hashable {
    let url: URL
    private let device: UInt64
    private let inode: UInt64
    private let created: Date

    init?(_ url: URL) {
        guard let attributes = try? shotFileManager.attributesOfItem(atPath: url.path) else { return nil }
        self.init(url, attributes: attributes)
    }

    private init?(_ url: URL, attributes: [FileAttributeKey: Any]) {
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let created = attributes[.creationDate] as? Date else { return nil }
        self.url = url
        self.device = device.uint64Value
        self.inode = inode.uint64Value
        self.created = created
    }

    // Take identity and size from the same snapshot on each stability check.
    var currentSize: Int? {
        guard let attributes = try? shotFileManager.attributesOfItem(atPath: url.path),
              CaptureFile(url, attributes: attributes) == self else { return nil }
        return attributes[.size] as? Int
    }

    var isCurrent: Bool { CaptureFile(url) == self }
    var isRecording: Bool { recordingExtensions.contains(url.pathExtension.lowercased()) }

    func delete() throws {
        guard isCurrent else { throw CocoaError(.fileNoSuchFile) }
        // Never recursively delete a directory that took the capture's place.
        guard unlink(url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// Rescans must skip every still-present capture, even for long recordings.
/// Keep at most one identity per path and retire it when the file goes away.
struct HandledCaptures {
    private var files: [URL: CaptureFile] = [:]

    func contains(_ file: CaptureFile) -> Bool { files[file.url] == file }

    mutating func insert(_ file: CaptureFile) { files[file.url] = file }

    mutating func forgetIfStale(_ url: URL) {
        // A delayed removal event may arrive after a replacement was pinned.
        if let known = files[url], !known.isCurrent { files[url] = nil }
    }

    mutating func retainPaths(_ paths: Set<URL>) {
        files = files.filter { paths.contains($0.key) }
    }
}
