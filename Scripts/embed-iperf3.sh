#!/bin/sh
# Copies the self-contained iperf3 binary (built by Scripts/build-iperf3.sh) into
# Netfang.app/Contents/Helpers and signs it with the same identity as the app.
# If no vendored binary exists the app falls back to a system iperf3 (e.g. Homebrew)
# at runtime and shows this in Settings.
set -eu

SRC="${SRCROOT}/Vendor/iperf3/bin/iperf3"
DEST_DIR="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers"

if [ ! -x "$SRC" ]; then
  echo "note: Vendor/iperf3/bin/iperf3 not found – run Scripts/build-iperf3.sh to embed iperf3. Falling back to a system iperf3 at runtime."
  rm -f "${DEST_DIR}/iperf3"
  exit 0
fi

mkdir -p "$DEST_DIR"
cp -f "$SRC" "$DEST_DIR/iperf3"
chmod 755 "$DEST_DIR/iperf3"

# License notice (BSD-3-Clause) must accompany the binary.
if [ -f "${SRCROOT}/Vendor/iperf3/LICENSE" ]; then
  mkdir -p "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
  cp -f "${SRCROOT}/Vendor/iperf3/LICENSE" "${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/iperf3-LICENSE.txt"
fi

IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:--}"
[ -z "$IDENTITY" ] && IDENTITY="-"
if [ "${ENABLE_HARDENED_RUNTIME:-NO}" = "YES" ] && [ "$IDENTITY" != "-" ]; then
  # Release with a real identity: hardened runtime + secure timestamp, as notarization requires.
  /usr/bin/codesign --force --options runtime --timestamp --sign "$IDENTITY" "$DEST_DIR/iperf3"
elif [ "${ENABLE_HARDENED_RUNTIME:-NO}" = "YES" ]; then
  /usr/bin/codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$DEST_DIR/iperf3"
else
  /usr/bin/codesign --force --timestamp=none --sign "$IDENTITY" "$DEST_DIR/iperf3"
fi
echo "Embedded iperf3 at $DEST_DIR/iperf3"
