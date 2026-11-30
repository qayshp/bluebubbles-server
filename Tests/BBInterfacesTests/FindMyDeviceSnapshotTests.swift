import BBCore
import BBInterfaces
import Foundation
import Testing

@Suite("Find My Devices snapshot")
struct FindMyDeviceSnapshotTests {

  @Test("An empty snapshot is valid, while malformed or ambiguous records fail atomically")
  func validatesIdentifiers() throws {
    #expect(try FindMyDeviceSnapshot(.array([])).payload == .array([]))
    #expect(throws: FindMyDeviceSnapshot.InvalidPayload.expectedArray) {
      try FindMyDeviceSnapshot(.null)
    }

    let valid: JSONValue = .object(["id": .string("example-device")])
    let invalid: [JSONValue] = [
      .null,
      .object(["id": .string(" \n ")]),
      .object(["id": .string("other-device"), "identifier": .string("third-device")]),
    ]
    for record in invalid {
      #expect(throws: FindMyDeviceSnapshot.InvalidPayload.invalidIdentifier) {
        try FindMyDeviceSnapshot(.array([valid, record]))
      }
    }
    #expect(throws: FindMyDeviceSnapshot.InvalidPayload.duplicateIdentifier) {
      try FindMyDeviceSnapshot(
        .array([valid, .object(["identifier": .string(" example-device ")])]))
    }
  }

  @Test("A snapshot keeps zero, false and null in available records and limits exported fields")
  func retainsOfflineDevices() throws {
    let source = try JSONValue.parse(
      Data(
        """
        [{"id":"example-device","name":"Test Device","batteryLevel":0,
          "address":null,"location":null,"serialNumber":"omit-example"},
         {"identifier":"second-device","batteryLevel":true}]
        """.utf8))
    let snapshot = try FindMyDeviceSnapshot(source)
    let first = try #require(snapshot.devices.first)
    #expect(first["id"] == .string("example-device"))
    #expect(first["identifier"] == first["id"])
    #expect(first["name"] == .string("Test Device"))
    #expect(first["batteryLevel"] == .double(0))
    #expect(first["address"] == .null)
    #expect(first["location"] == .null)
    #expect(first["serialNumber"] == nil)
    #expect(snapshot.devices[1]["batteryLevel"] == nil)
  }

  @Test("Both types of location preserve coordinate precision and project client integer fields")
  func normalizesLocationIntegers() throws {
    let source = try JSONValue.parse(
      Data(
        """
        [{"id":"example-device",
           "location":{"latitude":47.612345,"longitude":-122.334567,"horizontalAccuracy":6.5,
                       "timeStamp":1790000000123.4,"altitude":-33.5,"verticalAccuracy":9.5,
                       "floorLevel":4.5,"locationFinished":false},
           "crowdSourcedLocation":{"latitude":0,"longitude":2,"timeStamp":null,"altitude":false,
                                  "verticalAccuracy":9007199254740992,"floorLevel":0,"isOld":false}},
         {"id":"second-device","location":{"latitude":91,"longitude":0}}]
        """.utf8))
    let snapshot = try FindMyDeviceSnapshot(source)
    let device = try #require(snapshot.devices.first)
    let direct = try #require(device["location"])
    let crowd = try #require(device["crowdSourcedLocation"])
    #expect(direct["latitude"] == .double(47.612345))
    #expect(direct["longitude"] == .double(-122.334567))
    #expect(direct["horizontalAccuracy"] == .double(6.5))
    #expect(direct["timeStamp"] == .int64(1_790_000_000_123))
    #expect(direct["altitude"] == .int64(-33))
    #expect(direct["verticalAccuracy"] == .int64(10))
    #expect(direct["floorLevel"] == nil)
    #expect(direct["locationFinished"] == .bool(false))
    #expect(crowd["latitude"] == .double(0))
    #expect(crowd["timeStamp"] == .null)
    #expect(crowd["altitude"] == nil)
    #expect(crowd["verticalAccuracy"] == nil)
    #expect(crowd["floorLevel"] == .int64(0))
    #expect(crowd["isOld"] == .bool(false))
    #expect(snapshot.devices[1]["location"] == nil)
  }
}
