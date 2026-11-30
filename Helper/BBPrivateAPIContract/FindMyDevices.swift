/// The Devices collector runs independently of the Messages Friends helper.
public enum FindMyDevicesHelperAction: String, Sendable {
  case refresh = "refresh-findmy-devices"
}

public protocol FindMyDevicesAccess: Sendable {
  func refreshFindMyDevices() async throws -> WireJSON
}
