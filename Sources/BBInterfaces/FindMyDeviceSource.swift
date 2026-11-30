import BBCore
import BBPrivateAPIContract
import Darwin
import Foundation

/// Stores live snapshots and optionally reads an explicitly exported fallback.
public actor FindMyDeviceSource {
  private static let maximumBytes = 4 * 1024 * 1024
  private let path: String?
  private let clock: any BBClock
  private let refreshGate: IntervalGate
  private var lastGood: (data: JSONValue, cachedAt: Date)?
  private var lastLive: (data: JSONValue, cachedAt: Date)?
  private var refreshing = false

  public init() {
    self.init(clock: SystemClock())
  }

  init(clock: any BBClock) {
    self.init(path: nil, clock: clock)
  }

  public init?(path: String?) {
    guard let path, path.hasPrefix("/"), !path.contains("\0") else { return nil }
    self.init(path: path, clock: SystemClock())
  }

  private init(path: String?, clock: any BBClock) {
    self.path = path
    self.clock = clock
    refreshGate = IntervalGate(interval: .seconds(5), clock: clock)
  }

  func refresh(using helper: any FindMyDevicesAccess) async -> Bool {
    guard !refreshing else { return false }
    refreshing = true
    defer { refreshing = false }
    guard case .allowed = await refreshGate.attempt() else { return false }

    do {
      let reply = try await helper.refreshFindMyDevices()
      let payload = try JSONValue.parse(JSONEncoder().encode(reply))
      let snapshot = try FindMyDeviceSnapshot(helperReply: payload)
      guard snapshot.canUpdateCache else { return false }
      let previous = snapshot.isPartial ? read()?.data : nil
      lastLive = (snapshot.applying(to: previous), clock.now)
      return true
    } catch {
      return false
    }
  }

  func read() -> (data: JSONValue, cachedAt: Date)? {
    if let lastLive { return lastLive }
    guard let path else { return nil }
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
      let snapshot = try? FindMyDeviceSnapshot(payload), snapshot.canUpdateCache
    else { return lastGood }

    let modified = attributes.st_mtimespec
    let cachedAt = Date(
      timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1_000_000_000)
    lastGood = (snapshot.applying(to: lastGood?.data), cachedAt)
    return lastGood
  }
}
