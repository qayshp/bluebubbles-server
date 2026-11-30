import BBPrivateAPIContract
import Foundation
import Logging

/// Talks to the authorized Devices collector over its own verified connection.
public struct FindMyDevicesClient: FindMyDevicesAccess {
  private let transport: any PrivateAPITransport
  private let prepare: @Sendable () async throws -> Void

  public init(
    transport: any PrivateAPITransport, prepare: @escaping @Sendable () async throws -> Void = {}
  ) {
    self.transport = transport
    self.prepare = prepare
  }

  public static func verifiedTransport(logger: Logger) -> SocketTransport {
    SocketTransport(
      listeners: [.init(path: SocketLocation.findMyDevicesSocket, host: HelperHost.findMy)],
      validator: CodeSignaturePeerValidator.findMyApp(logger: logger), logger: logger)
  }

  public func refreshFindMyDevices() async throws -> WireJSON {
    guard await transport.connectedProcesses.contains(HelperHost.findMy) else {
      throw PrivateAPIError.notConnected
    }
    try await prepare()
    let action = FindMyDevicesHelperAction.refresh
    guard
      let reply = try await transport.request(
        action: action.rawValue, data: .emptyObject, timeout: .seconds(15),
        process: HelperHost.findMy)
    else {
      throw PrivateAPIError.protocolMismatch("the Find My Devices helper returned no snapshot")
    }
    return reply
  }
}
