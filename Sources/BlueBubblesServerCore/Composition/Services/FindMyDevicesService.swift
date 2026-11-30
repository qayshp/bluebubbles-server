import AppKit
import BBBuiltIns
import BBCore
import BBInterfaces
import BBPrivateAPI
import BBPrivateAPIContract
import BBServiceKit
import Logging

actor FindMyDevicesService: Service, GatedService {
  static let manifest = BuiltInManifests.findMyDevices

  typealias Host = any FindMyDevicesPublishing & LoggerProviding & HealthChangeReporting
  private let host: Host
  private let logger: Logger
  private var transport: SocketTransport?
  private let readiness = OwnedTask()

  init(host: Host) {
    self.host = host
    logger = host.logger
  }

  func canRun() async -> Bool {
    guard #available(macOS 15, *) else { return false }
    return host.findMyDevicesEnabled
  }

  func start() async throws {
    let listener = FindMyDevicesClient.verifiedTransport(logger: logger)
    let events = await listener.events
    do {
      try await listener.start()
    } catch {
      await listener.stop()
      throw error
    }
    transport = listener
    await host.publishFindMyDevices(
      FindMyDevicesClient(transport: listener, prepare: { try await Self.showDevices() }))
    readiness.run { [host] in
      for await event in events {
        switch event {
        case .helperRegistered, .helperDisconnected:
          await host.serviceHealthDidChange(Self.id)
        default: break
        }
      }
    }
  }

  private static func showDevices() async throws {
    guard let view = URL(string: "findmy://devices") else {
      throw PrivateAPIError.transportUnavailable("the Find My Devices view URL is invalid")
    }
    let app = URL(fileURLWithPath: "/System/Applications/FindMy.app", isDirectory: true)

    // The helper waits for the app's Devices data source. Send the view URL to Apple's app
    // explicitly so a different application registered for the scheme cannot receive it.
    let _: Void = try await awaitContinuation(
      timeout: .seconds(5),
      timeoutError: { PrivateAPIError.timedOut(method: "opening the Find My Devices view") },
      register: { continuation in
        await MainActor.run {
          guard !continuation.isResolved else { return }
          let configuration = NSWorkspace.OpenConfiguration()
          configuration.activates = false
          NSWorkspace.shared.open(
            [view], withApplicationAt: app, configuration: configuration
          ) { _, error in
            if let error {
              continuation.resume(throwing: error)
            } else {
              continuation.resume(returning: ())
            }
          }
        }
      },
      abandon: { _ in })
  }

  func stop() async {
    await host.publishFindMyDevices(nil)
    await readiness.stop()
    await transport?.stop()
    transport = nil
  }

  var health: ServiceHealth {
    get async {
      guard let transport else { return .stopped }
      if await transport.connectedProcesses.contains(HelperHost.findMy) { return .running }
      return .degraded(reason: "Waiting for the verified Find My Devices helper.")
    }
  }
}
