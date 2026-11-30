import BBCore
import Foundation

/// Validated Devices data from a v1 Server or collector. Missing or ambiguous device identities
/// invalidate the snapshot, so callers can keep their previous result.
public struct FindMyDeviceSnapshot: Sendable, Equatable {
  public let devices: [JSONValue]
  public let isPartial: Bool

  public var payload: JSONValue { .array(devices) }

  /// A complete empty result confirms there are no devices. An all-skipped reply cannot
  /// confirm that the list is empty or make an older snapshot current.
  var canUpdateCache: Bool { !isPartial || !devices.isEmpty }

  public enum InvalidPayload: Error, Equatable {
    case expectedArray
    case invalidCompletion
    case invalidIdentifier
    case duplicateIdentifier
  }

  public init(_ payload: JSONValue) throws {
    if let exported = payload.arrayValue {
      try self.init(records: exported, isPartial: false)
    } else {
      try self.init(helperReply: payload)
    }
  }

  /// The live helper must include completion metadata before its reply can replace the cache.
  init(helperReply payload: JSONValue) throws {
    guard let records = payload["devices"]?.arrayValue else {
      throw InvalidPayload.expectedArray
    }
    guard payload["error"] == nil, let partial = payload["partial"]?.boolValue,
      let skipped = payload["skippedDevices"]?.intValue, skipped >= 0,
      partial == (skipped > 0)
    else { throw InvalidPayload.invalidCompletion }
    try self.init(records: records, isPartial: partial)
  }

  private init(records: [JSONValue], isPartial: Bool) throws {
    self.isPartial = isPartial
    var identifiers = Set<String>()
    devices = try records.map { record in
      let identifier = Self.nonemptyString(record["identifier"])
      let id = Self.nonemptyString(record["id"])
      guard let canonicalID = identifier ?? id, identifier == nil || id == nil || identifier == id
      else { throw InvalidPayload.invalidIdentifier }
      guard identifiers.insert(canonicalID).inserted else {
        throw InvalidPayload.duplicateIdentifier
      }

      var result: [String: JSONValue] = [
        "identifier": .string(canonicalID), "id": .string(canonicalID),
      ]
      for key in Self.deviceStrings {
        result[key] = Self.stringOrNull(record[key])
      }
      let displayName = Self.stringOrNull(record["displayName"])
      let model = Self.stringOrNull(record["model"])
      result["deviceDisplayName"] = result["deviceDisplayName"] ?? displayName
      result["rawDeviceModel"] = result["rawDeviceModel"] ?? model
      result["deviceModel"] = result["deviceModel"] ?? model ?? result["rawDeviceModel"]
      result["modelDisplayName"] =
        result["modelDisplayName"] ?? displayName ?? result["rawDeviceModel"]
      for (clientKey, helperKey) in Self.helperAliases {
        result[clientKey] = result[clientKey] ?? Self.stringOrNull(record[helperKey])
      }
      if let battery = Self.number(record["batteryLevel"]), (0...1).contains(battery) {
        result["batteryLevel"] = .double(battery)
      } else if record["batteryLevel"] == .null {
        result["batteryLevel"] = .null
      }
      result["address"] = Self.address(record["address"])
      result["location"] = Self.location(record["location"])
      result["crowdSourcedLocation"] = Self.location(record["crowdSourcedLocation"])
      return .object(result)
    }
  }

  func applying(to previous: JSONValue?) -> JSONValue {
    guard isPartial, let previous = previous?.arrayValue else { return payload }

    let incoming = Dictionary(
      uniqueKeysWithValues: devices.compactMap { record in
        record["id"]?.stringValue.map { ($0, record) }
      })
    let existingIDs = Set(previous.compactMap { $0["id"]?.stringValue })
    let updated = previous.map { record in
      record["id"]?.stringValue.flatMap { incoming[$0] } ?? record
    }
    let additions = devices.filter { record in
      record["id"]?.stringValue.map { !existingIDs.contains($0) } ?? false
    }
    return .array(updated + additions)
  }

  private static let deviceStrings = [
    "name", "deviceDisplayName", "modelDisplayName", "deviceModel", "rawDeviceModel",
    "systemVersion", "deviceClass", "batteryStatus", "deviceStatus", "deviceDiscoveryId", "baUuid",
  ]

  private static let helperAliases = [
    "deviceClass": "category", "deviceStatus": "deviceConnectedState",
    "deviceDiscoveryId": "discoveryIdentifier", "baUuid": "baIdentifier",
  ]

  private static let addressStrings = [
    "label", "countryCode", "administrativeArea", "locality", "mapItemFullAddress",
  ]

  private static func nonemptyString(_ value: JSONValue?) -> String? {
    guard let candidate = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !candidate.isEmpty
    else { return nil }
    return candidate
  }

  private static func stringOrNull(_ value: JSONValue?) -> JSONValue? {
    if value == .null { return value }
    guard let string = nonemptyString(value) else { return nil }
    return .string(string)
  }

  private static func address(_ value: JSONValue?) -> JSONValue? {
    if value == .null { return value }
    guard case .object = value else { return nil }
    var result: [String: JSONValue] = [:]
    for key in addressStrings {
      result[key] = stringOrNull(value?[key])
    }
    let lines = value?["formattedAddressLines"]?.arrayValue?.compactMap(nonemptyString) ?? []
    guard !result.isEmpty || !lines.isEmpty else { return nil }
    result["formattedAddressLines"] = .array(lines.map(JSONValue.string))
    return .object(result)
  }

  private static func location(_ value: JSONValue?) -> JSONValue? {
    if value == .null { return value }
    guard let latitude = number(value?["latitude"]), (-90...90).contains(latitude),
      let longitude = number(value?["longitude"]), (-180...180).contains(longitude)
    else { return nil }

    var result: [String: JSONValue] = [
      "latitude": .double(latitude), "longitude": .double(longitude),
    ]
    result["positionType"] = stringOrNull(value?["positionType"])
    result["horizontalAccuracy"] = number(value?["horizontalAccuracy"]).map(JSONValue.double)
    if value?["horizontalAccuracy"] == .null { result["horizontalAccuracy"] = .null }

    // Shipped clients decode these fields as integers. Fractional floors have no known
    // meaning and are omitted. The other measurements use the existing v1 rounding rule.
    for key in ["altitude", "verticalAccuracy", "timeStamp", "floorLevel"] {
      result[key] = integer(value?[key], rounding: key != "floorLevel")
    }
    for key in ["isInaccurate", "isOld", "locationFinished"] {
      if let field = value?[key], field.isNull || field.boolValue != nil {
        result[key] = field
      }
    }
    return .object(result)
  }

  private static func number(_ value: JSONValue?) -> Double? {
    let candidate: Double?
    switch value {
    case .int(let number): candidate = Double(number)
    case .int64(let number): candidate = Double(number)
    case .double(let number): candidate = number
    case .string(let number):
      candidate = Double(number.trimmingCharacters(in: .whitespacesAndNewlines))
    default: candidate = nil
    }
    guard let candidate, candidate.isFinite else { return nil }
    return candidate
  }

  private static func integer(_ value: JSONValue?, rounding: Bool) -> JSONValue? {
    if value == .null { return value }
    guard let number = number(value) else { return nil }
    let lower = number.rounded(.down)
    // JavaScript Math.round resolves a half toward positive infinity, even below zero.
    let candidate = rounding ? (number - lower < 0.5 ? lower : lower + 1) : number
    guard candidate.magnitude <= 9_007_199_254_740_991, let exact = Int64(exactly: candidate)
    else { return nil }
    return .int64(exact)
  }
}
