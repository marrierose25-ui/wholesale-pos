#!/usr/bin/env bash
# Builds the four apps for run.sh into $APKS. The old one comes from the
# version the client has, in a checkout of its own.
set -euo pipefail
APKS=${APKS:?folder for the apps}
OLD=${OLD:-d169c263b752ce3ad12be71a9510753ec1d17a6d}
here=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)/old
mkdir -p "$APKS"

make() { # name, then what flutter needs
  local name=$1; shift
  flutter build apk --release --target-platform android-x64 "$@"
  cp build/app/outputs/flutter-apk/app-release.apk "$APKS/$name.apk"
}

git -C "$here" worktree add --detach "$work" "$OLD"
mkdir -p "$work/frontend/integration_test/upgrade"
cp "$here/integration_test/upgrade/old_shop.dart.txt" \
  "$work/frontend/integration_test/upgrade/old_shop.dart"
cd "$work/frontend"
flutter pub get
make old -t integration_test/upgrade/old_shop.dart

cd "$here"
make check -t integration_test/upgrade/phone_shop.dart --dart-define=STEP=check
make sell -t integration_test/upgrade/phone_shop.dart --dart-define=STEP=sell
make real
