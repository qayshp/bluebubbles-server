import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBSettings
import BBSystem
import BBTestSupport
import Foundation
import Testing

@Suite("FindMy Devices source")
struct FindMyDeviceSourceTests {
  private struct Host: FindMyProviding, SettingsProviding {
    let findMy: FindMyInterface
    let settings: SettingsStore

    func findMyInterface() async -> FindMyInterface { findMy }
  }

  @Test("Both Devices routes use a private export, keep the last good export, and honor removal")
  func routesReadSameExport() async throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let url = directory.appendingPathComponent("devices.json")

    let provider = try #require(FindMyDeviceSource(path: url.path))
    let interface = FindMyInterface(
      runtime: FindMyRuntime(), privateAPI: nil, deviceSource: provider)
    var registry = HandlerRegistry()
    FindMyHandlers.register(
      into: &registry, context: Host(findMy: interface, settings: try await TestSettings.store()))

    let get = try #require(registry.handler(for: .findmyDevices))
    let refresh = try #require(registry.handler(for: .findmyRefreshDevices))
    let getRequest = APIRequestContext(method: .get, path: "/api/v1/icloud/findmy/devices")
    let refreshRequest = APIRequestContext(
      method: .post, path: "/api/v1/icloud/findmy/devices/refresh")

    func export(_ contents: String, permissions: Int = 0o600) throws {
      try Data(contents.utf8).write(to: url, options: .atomic)
      try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    try export(#"[{"id":"sample-device","batteryLevel":0}]"#)
    guard case .data(let valid, _, _) = try await get(getRequest),
      case .data(let refreshed, let metadata, _) = try await refresh(refreshRequest)
    else {
      Issue.record("Devices did not return a data response")
      return
    }
    #expect(valid?[0]?["id"] == .string("sample-device"))
    #expect(valid?[0]?["batteryLevel"] == .double(0))
    #expect(refreshed == valid)
    #expect(metadata?["refreshed"] == .bool(false))
    #expect(metadata?["cachedAt"]?.intValue != nil)

    try export(
      """
      {"devices":[{"identifier":"second-device","displayName":"Sample Watch",
                   "model":"WatchFixture","deviceConnectedState":"connected"}],
       "partial":true,"skippedDevices":1}
      """)
    let partial = await interface.devices()
    #expect(partial.data[0] == valid?[0])
    #expect(partial.data[1]?["id"] == .string("second-device"))
    #expect(partial.data[1]?["deviceDisplayName"] == .string("Sample Watch"))
    #expect(partial.data[1]?["deviceModel"] == .string("WatchFixture"))
    #expect(partial.data[1]?["deviceStatus"] == .string("connected"))

    try export(#"{"devices":[],"partial":false,"skippedDevices":1}"#)
    let inconsistent = await interface.devices()
    #expect(inconsistent.data == partial.data)

    try export(#"[{"id":"duplicate"},{"id":"duplicate"}]"#)
    let cached = await interface.devices()
    #expect(cached.data == partial.data)

    try export("[]")
    let empty = await interface.devices()
    #expect(empty.data == .array([]))

    try export(#"[{"id":"insecure-export"}]"#, permissions: 0o644)
    let rejected = await interface.devices()
    #expect(rejected.data == FindMyInterface.cachedDevices())

    try files.removeItem(at: url)
    let removed = await interface.devices()
    #expect(removed.data == FindMyInterface.cachedDevices())
  }
}
