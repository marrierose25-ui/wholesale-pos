#!/usr/bin/env bash
# Builds the four apps for run.sh into $APKS.
set -euo pipefail
APKS=${APKS:?folder for the apps}
here=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$APKS"

make() { # name, then what flutter needs
  local name=$1; shift
  flutter build apk --release --target-platform android-x64 "$@"
  cp build/app/outputs/flutter-apk/app-release.apk "$APKS/$name.apk"
}

cd "$here"
make fill -t integration_test/upgrade/phone_shop.dart --dart-define=STEP=fill
make check -t integration_test/upgrade/phone_shop.dart --dart-define=STEP=check
make sell -t integration_test/upgrade/phone_shop.dart --dart-define=STEP=sell
make real
