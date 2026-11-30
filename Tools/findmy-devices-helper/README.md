# Devices helper for the Swift server

This development companion uses the Devices collector from helper PR #66. The
build requires commit `9a3898962eeb14544e40170f684e8965a8ab3b3a` from the contributor
fork. It adapts the existing collector to the Swift server's length-prefixed Unix
socket and accepts only Devices refresh requests. The server admits the Apple-signed
Find My process, and the companion checks the server's code-directory hash before
it registers or reads requests. [Helper PR #66](https://github.com/BlueBubblesApp/bluebubbles-helper/pull/66)

## Pair a development build

Use the exact pinned helper checkout and the CDHash of the final signed Swift
server **executable** for the architecture that will run. An application bundle's
executable is under `Contents/MacOS`. The hash is reported by
`codesign -dv --verbose=4`. Rebuild the companion after signing a new server binary.

```sh
bash Tools/findmy-devices-helper/build.sh \
  /path/to/bluebubbles-helper "$SERVER_CDHASH" /path/to/artifacts
```

The output directory contains an unsigned `BlueBubblesFindMyHelper.dylib` with
`x86_64` and `arm64e` slices and `FindMyServerCDHash.txt` with their expected
server hashes. For both server architectures, pass the Intel server's CDHash
first and the Apple Silicon server's CDHash as the optional final argument.
The build works from a temporary copy of the source. Pairing and the existing
authorized collector setup are separate from the unsigned Server artifact.

## Verify the transport and live behavior

Run the isolated socket tests with
`bash Tools/findmy-devices-helper/build.sh --test /path/to/bluebubbles-helper`.
They use signed fixture processes, a temporary socket, and synthetic Devices data.
They cover an authenticated refresh, refusal of a peer with a different signature,
and rejection of an oversized frame. Live registration in Apple's Find My process and
the contents of a real Devices snapshot need a separate check.

On representative Intel and Apple Silicon Macs with the separately authorized
companion, verify the following in an isolated test configuration.

- Confirm that the server shows the verified helper as connected.
- Refresh Devices from an existing client and confirm that it decodes the current
  snapshot. `refreshed: true` records an accepted snapshot, which may contain
  last-known locations.
- Disconnect and reconnect the helper. Verify that the Devices list remains
  available from the cache during the interruption and updates after a refresh.
