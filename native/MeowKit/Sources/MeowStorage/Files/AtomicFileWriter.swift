import Foundation
import Darwin

public enum AtomicFileWriter {
    public static func write(_ data: Data, to destination: URL,
                             attributes: [FileAttributeKey: Any]? = nil) throws {
        try write(to: destination, attributes: attributes) { handle in try handle.write(contentsOf: data) }
    }

    public static func write(to destination: URL, attributes: [FileAttributeKey: Any]? = nil,
                             stream: (FileHandle) throws -> Void) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString.lowercased()).stage")
        let descriptor = Darwin.open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        var committed = false
        var descriptorIsOpen = true
        defer {
            if descriptorIsOpen { _ = Darwin.close(descriptor) }
            if !committed { _ = Darwin.unlink(stage.path) }
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        if let attributes { try manager.setAttributes(attributes, ofItemAtPath: stage.path) }
        try stream(handle)
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        let closeResult = Darwin.close(descriptor)
        descriptorIsOpen = false
        guard closeResult == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        var mutable = stage
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
        guard Darwin.rename(stage.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno)!)
        }
        committed = true
    }
}
