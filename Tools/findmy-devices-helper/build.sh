#!/bin/bash

set -euo pipefail

tools_dir="$(cd "$(dirname "$0")" && pwd)"
revision=9a3898962eeb14544e40170f684e8965a8ab3b3a
if [[ $# == 1 && "$1" == --revision ]]; then
    printf '%s\n' "$revision"
    exit 0
fi
scratch="$(mktemp -d /tmp/bb-findmy-helper.XXXXXX)"
trap 'rm -rf -- "$scratch"' EXIT
output_directory=''

if [[ $# == 2 && "$1" == --test ]]; then
    helper_checkout="$2"
    xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
        "$tools_dir/PeerFixture.m" -framework Foundation -o "$scratch/verified-peer"
    codesign --force --sign - --identifier com.bluebubbles.test.verified-peer "$scratch/verified-peer"
    server_cdhash="$(codesign -dv --verbose=4 "$scratch/verified-peer" 2>&1 | sed -n 's/^CDHash=//p')"
    cp "$scratch/verified-peer" "$scratch/unverified-peer"
    codesign --force --sign - --identifier com.bluebubbles.test.unverified-peer "$scratch/unverified-peer"
elif [[ $# == 3 || $# == 4 ]]; then
    helper_checkout="$1"
    server_cdhash="$2"
    output_directory="$3"
else
    printf 'Usage: %s HELPER_CHECKOUT SERVER_CDHASH OUTPUT_DIRECTORY [ARM64_SERVER_CDHASH]\n       %s --test HELPER_CHECKOUT\n' "$0" "$0" >&2
    exit 2
fi
arm_server_cdhash="${4:-$server_cdhash}"
if [[ ! "$server_cdhash" =~ ^[[:xdigit:]]{40}$ || ! "$arm_server_cdhash" =~ ^[[:xdigit:]]{40}$ ]]; then
    printf 'Server CDHashes must be 40-digit hexadecimal values from signed executables.\n' >&2
    exit 2
fi

# Work from the pinned tracked tree and leave the caller's checkout alone.
git -C "$helper_checkout" archive "$revision" 'FindMy/MacOS-15+' | tar -xf - -C "$scratch"
helper="$scratch/FindMy/MacOS-15+"
cp "$tools_dir/ServerConnection.m" "$helper/BlueBubblesHelper/ServerConnection.m"
printf '#if defined(__aarch64__)\n#define BB_SWIFT_SERVER_CDHASH "%s"\n#else\n#define BB_SWIFT_SERVER_CDHASH "%s"\n#endif\n' \
    "$arm_server_cdhash" "$server_cdhash" \
    > "$helper/BlueBubblesHelper/SwiftServerIdentity.h"

# This vendored version can connect to AF_UNIX, but its descriptor accessor omits it.
# Add the Unix descriptor to that accessor without changing TCP behavior.
python3 - "$helper/Pods/CocoaAsyncSocket/Source/GCD/GCDAsyncSocket.m" <<'PY'
from pathlib import Path
import sys

file = Path(sys.argv[1])
source = file.read_text()
signature = "- (int)socketFD\n{"
start = source.index(signature)
end = source.index("\n}", start)
method = source[start:end]
original = "\n\telse\n\t\treturn socket6FD;"
assert method.count(original) == 1, "Unexpected CocoaAsyncSocket descriptor accessor"
patched = method.replace(
    original, "\n\telse if (socket6FD != SOCKET_NULL)\n\t\treturn socket6FD;"
    "\n\telse\n\t\treturn socketUN;",
)
file.write_text(source[:start] + patched + source[end:])
PY

if [[ -n "${output_directory:-}" ]]; then
    # Match the system host's arm64e subtype using the same pinned Xcode recipe.
    python3 - "$helper/scripts/build-universal.sh" <<'PY'
from pathlib import Path
import re
import sys

file = Path(sys.argv[1])
source = file.read_text()
patched, count = re.subn(r"\barm64\b", "arm64e", source)
assert count == 3, "Unexpected helper architecture build recipe"
# The companion already targets macOS 15. Build its vendored pods at the same floor,
# since the macOS 27 SDK no longer accepts their original deployment targets.
active_arch = "        ONLY_ACTIVE_ARCH=NO "
assert patched.count(active_arch) == 1, "Unexpected helper Xcode build settings"
deployment_target = "        MACOSX_DEPLOYMENT_TARGET=15.0 " + chr(92) + "\n"
patched = patched.replace(active_arch, deployment_target + active_arch, 1)
verification = 'lipo "$OUTPUT" -verify_arch x86_64 arm64e\n'
assert patched.count(verification) == 1, "Unexpected helper architecture verification"
file.write_text(patched.replace(verification, "", 1))
PY
    bash "$helper/scripts/build-universal.sh"
    source "$tools_dir/../helper-build.sh"
    bb_assert_injectable_slices "$helper/dist/BlueBubblesFindMyHelper.dylib" x86_64 arm64e
    mkdir -p "$output_directory"
    cp "$helper/dist/BlueBubblesFindMyHelper.dylib" "$output_directory/BlueBubblesFindMyHelper.dylib"
    printf 'x86_64 helper: %s\narm64e helper: %s\n' "$server_cdhash" "$arm_server_cdhash" \
        > "$output_directory/FindMyServerCDHash.txt"
    exit 0
fi

source_directory="$helper/BlueBubblesHelper"
socket_directory="$helper/Pods/CocoaAsyncSocket/Source/GCD"
xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-deprecated-declarations \
    -I "$source_directory" -I "$socket_directory" \
    "$source_directory/ServerConnection.m" "$socket_directory/GCDAsyncSocket.m" \
    "$tools_dir/TransportTests.m" -framework Foundation -framework Security -framework CFNetwork \
    -o "$scratch/transport-tests"
for peer in verified-peer unverified-peer; do
    socket_path="$scratch/$peer.sock"
    "$scratch/$peer" "$socket_path" "$peer" &
    peer_pid=$!
    for _ in {1..100}; do
        [[ ! -S "$socket_path" ]] || break
        sleep 0.05
    done
    # Reap the fixture even when the client reports a failure.
    client_status=0
    "$scratch/transport-tests" "$socket_path" "$peer" || client_status=$?
    peer_status=0
    wait "$peer_pid" || peer_status=$?
    [[ "$client_status" == 0 && "$peer_status" == 0 ]]
done
