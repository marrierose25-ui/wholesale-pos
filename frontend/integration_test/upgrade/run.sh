#!/usr/bin/env bash
# The client's old version is updated on a real Android system, and the app is
# killed in the middle of selling. Nothing may be lost. See phone_shop.dart.
#   build.sh makes the four apps in $APKS first; a device must be connected.
set -euo pipefail
APKS=${APKS:?folder with old.apk check.apk sell.apk real.apk}
APP=com.umer.wholesale_pos_app

start() {
  adb logcat -c
  adb shell am start -W -n $APP/.MainActivity >/dev/null
}

# Waits until the app says "SHOP <words>" and prints it.
heard() {
  local line=''
  for _ in $(seq 1 180); do
    line=$(adb logcat -d -s flutter | grep -E "SHOP ($1|FAILED)" | tail -n 1 || true)
    [ -n "$line" ] && break
    sleep 1
  done
  echo "$line"
  if [ -z "$line" ] || [[ "$line" == *FAILED* ]]; then
    adb logcat -d | grep -E 'flutter|AndroidRuntime|SHOP' | tail -n 60
    exit 1
  fi
}

alive() {
  sleep "$1"
  adb shell pidof $APP >/dev/null || { echo "the app closed by itself"; adb logcat -d | tail -n 100; exit 1; }
}

adb uninstall $APP >/dev/null 2>&1 || true
echo '== the old version makes a shop'
adb install "$APKS/old.apk"
# Android may start a new program twice right after it was put on.
for _ in 1 2 3; do
  start
  if (heard FILLED); then break; fi
  adb shell pm clear $APP
done
adb logcat -d -s flutter | grep -q 'SHOP FILLED'
alive 10

echo '== the new version over it'
adb install -r "$APKS/check.apk"
start; heard KEPT; alive 15
adb exec-out screencap -p > "$APKS/updated.png"

echo '== killed while selling'
adb install -r "$APKS/sell.apk"
for round in $(seq 1 20); do
  start; heard WHOLE
  sleep "$((RANDOM % 4)).$((RANDOM % 10))"
  adb shell am force-stop $APP
done
start; heard WHOLE
adb logcat -d -s flutter | grep -qE 'SHOP WHOLE [1-9]' || { echo 'nothing was sold'; exit 1; }

echo '== the real app on the same data, opened and closed'
adb install -r "$APKS/real.apk"
for round in 1 2 3; do
  start; alive 10
  adb shell input keyevent KEYCODE_HOME; sleep 2
  adb shell am force-stop $APP
done
start; alive 15
adb exec-out screencap -p > "$APKS/real.png"
if adb logcat -d | grep -E 'FATAL EXCEPTION|Unhandled Exception'; then exit 1; fi
echo '== nothing lost'
