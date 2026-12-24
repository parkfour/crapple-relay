#!/bin/bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

echo "=================================================="
echo " Building iMessage Relay Daemon for macOS $(sw_vers -productVersion 2>/dev/null || echo "12+")"
echo "=================================================="

OUTPUT="imessage-relay"
ENTITLEMENTS="entitlements.plist"
VERSION="v0.3.0"
GIT_COMMIT=$(git rev-parse HEAD 2>/dev/null || echo "unknown")

# 1. Compile. Private frameworks are dlopen()ed at runtime (Sources/IMCoreRuntime.m),
#    so no private .tbd stubs are needed from the SDK.
echo "[+] Compiling native daemon with clang (version $VERSION, commit $GIT_COMMIT)..."
clang -fobjc-arc \
      -fno-modules \
      -O2 \
      -Wall \
      -Wno-deprecated-declarations \
      -DRELAY_VERSION="\"$VERSION\"" \
      -DRELAY_COMMIT_HASH="\"$GIT_COMMIT\"" \
      -mmacosx-version-min=12.0 \
      -framework Foundation \
      -lsqlite3 \
      -I. \
      Sources/*.m \
      Sources/*.c \
      main.m \
      -o "$OUTPUT"

# 2. Ad-hoc code sign with the required private entitlements
echo "[+] Signing binary with entitlements..."
codesign -s - --force --entitlements "$ENTITLEMENTS" "$OUTPUT"

echo "[+] Verifying code signature..."
codesign -v "$OUTPUT"

echo "=================================================="
echo " Build successful: $DIR/$OUTPUT"
echo " Diagnose: ./$OUTPUT --probe"
echo " Run with: RELAY_AUTH_TOKEN=<token> ./$OUTPUT --port 5569"
echo "=================================================="
