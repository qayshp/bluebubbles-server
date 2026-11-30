import BBCore
import Darwin
import Foundation

/// Reads a snapshot explicitly exported by an authorized Devices collector.
public actor FindMyDeviceSource {
  private static let maximumBytes = 4 * 1024 * 1024
  private let path: String
  private var lastGood: (data: JSONValue, cachedAt: Date)?

  public init?(path: String?) {
    guard let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
    self.path = path
  }

  func read() -> (data: JSONValue, cachedAt: Date)? {
    let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else {
      lastGood = nil
      return nil
    }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? file.close() }

    var attributes = stat()
    guard fstat(descriptor, &attributes) == 0,
      attributes.st_mode & S_IFMT == S_IFREG,
      attributes.st_uid == geteuid(), attributes.st_mode & 0o077 == 0
    else {
      lastGood = nil
      return nil
    }

    guard attributes.st_size <= Self.maximumBytes,
      let bytes = try? file.read(upToCount: Self.maximumBytes + 1),
      bytes.count <= Self.maximumBytes,
      let payload = try? JSONValue.parse(bytes),
      let snapshot = try? FindMyDeviceSnapshot(payload)
    else { return lastGood }

    let modified = attributes.st_mtimespec
    let cachedAt = Date(
      timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1_000_000_000)
    lastGood = (snapshot.applying(to: lastGood?.data), cachedAt)
    return lastGood
  }
}
