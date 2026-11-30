# Devices helper for the Swift server

The existing Devices collector is pinned at helper commit
`9a3898962eeb14544e40170f684e8965a8ab3b3a`. This build swaps its TCP transport
for the Swift server's length-prefixed Unix socket. It accepts only the Devices
refresh action and verifies the server's code signature before sending registration
or reading requests.

Build the helper from a checkout containing that exact commit. Use the CDHash of
the final signed Swift server **executable**, as reported by
`codesign -dv --verbose=4` on the architecture that will run. An application
bundle's executable is under `Contents/MacOS`. A new server build or signature
needs a matching helper build.

```sh
bash Tools/findmy-devices-helper/build.sh \
  /path/to/bluebubbles-helper "$SERVER_CDHASH" /path/to/artifacts
```

The build produces an unsigned `BlueBubblesFindMyHelper.dylib` with `x86_64` and
`arm64e` slices for Find My, along with the expected server CDHash for each
slice. When pairing with one signed server architecture, pass its single
CDHash. To pair with both server architectures, pass the Intel server's CDHash
first and the Apple Silicon server's CDHash as the optional final argument.
The build uses a temporary directory and leaves the source checkout intact.
It neither installs nor starts the helper.

Run the isolated socket tests with `bash Tools/findmy-devices-helper/build.sh --test
/path/to/bluebubbles-helper`. They use signed fixture binaries and a temporary
socket. The tests cover an authenticated refresh, refusal of an untrusted peer,
and the frame size bound.
