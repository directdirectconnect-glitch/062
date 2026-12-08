#!/bin/sh
set -eu

: > emulator-start.log
: > emulator-home-ui.xml
: > emulator-learn-ui.xml
: > emulator-full.log
: > emulator-crash.log
trap 'adb logcat -d -v time > emulator-full.log 2>&1 || true; adb logcat -d -b crash > emulator-crash.log 2>&1 || true' EXIT

PKG=com.example.english1000.offlinevoskqa
ACT=com.example.english1000.MainActivity

adb install -r app/build/outputs/apk/debug/app-debug.apk
adb shell am force-stop "$PKG"
adb logcat -c
adb shell am start -W -n "$PKG/$ACT" | tee emulator-start.log
grep -Eq '^Status: ok' emulator-start.log
grep -Eq '^LaunchState: COLD' emulator-start.log

pid="$(adb shell pidof "$PKG" | tr -d '\r')"
test -n "$pid"
echo "COLD_START_PID=$pid"
for i in $(seq 1 20); do
  sleep 1
  current="$(adb shell pidof "$PKG" | tr -d '\r')"
  test "$current" = "$pid" || {
    echo "FAIL: cold-start PID changed at second $i (expected $pid, got ${current:-<none>})"
    exit 1
  }
done

adb logcat -d -b crash > emulator-crash.log
if grep -E 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SIGABRT' emulator-crash.log; then
  cat emulator-crash.log
  exit 1
fi
echo "LAZY_CANDIDATE_COLD_START_20_SECONDS: PASS"

adb shell uiautomator dump /sdcard/englishwords-home.xml
adb shell cat /sdcard/englishwords-home.xml > emulator-home-ui.xml
python3 - <<'PY'
import re, subprocess, xml.etree.ElementTree as ET
root = ET.parse("emulator-home-ui.xml").getroot()
nodes = [(e.attrib.get("text", ""), e.attrib.get("bounds", "")) for e in root.iter("node")]
target = next(((text, bounds) for text, bounds in nodes if
               "Учить слова" in text or "Изучение слов" in text or "Learn Words" in text), None)
if target is None:
    print("HOME_NODES:", nodes)
    raise SystemExit("FAIL: Learn Words button not found")
coords = [int(v) for v in re.findall("[0-9]+", target[1])]
subprocess.run(["adb", "shell", "input", "tap", str((coords[0]+coords[2])//2),
                str((coords[1]+coords[3])//2)], check=True)
print("LEARN_BUTTON_TAPPED:", target[0])
PY

sleep 2
adb shell uiautomator dump /sdcard/englishwords-learn.xml
adb shell cat /sdcard/englishwords-learn.xml > emulator-learn-ui.xml
python3 - <<'PY'
import xml.etree.ElementTree as ET
root = ET.parse("emulator-learn-ui.xml").getroot()
texts = " ".join(node.attrib.get("text", "") + " " + node.attrib.get("content-desc", "")
                 for node in root.iter("node"))
has_title = any(x in texts for x in ("Учить слова", "Learn words"))
has_start = any(x in texts for x in ("Начать обучение", "Start learning"))
if not has_title or not has_start:
    print("LEARN_UI_TEXT:", texts)
    raise SystemExit("FAIL: lesson title or Start learning control not found")
print("LAZY_CANDIDATE_LEARN_SCREEN_UI: PASS")
PY

for i in $(seq 1 30); do
  sleep 1
  current="$(adb shell pidof "$PKG" | tr -d '\r')"
  test "$current" = "$pid" || {
    echo "FAIL: lesson-screen PID changed at second $i (expected $pid, got ${current:-<none>})"
    exit 1
  }
done

adb logcat -d -v time > emulator-full.log
adb logcat -d -b crash > emulator-crash.log
if grep -E 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SIGABRT' emulator-crash.log; then
  cat emulator-crash.log
  exit 1
fi
if grep -E 'LAZY_VITS_INIT_BEGIN|VITS_PREPARE_BEGIN' emulator-full.log; then
  echo "FAIL: VITS initialized before a speech request"
  exit 1
fi
echo "LAZY_CANDIDATE_LEARN_SCREEN_SAME_PID_30_SECONDS: PASS"
echo "LAZY_VITS_NOT_INITIALIZED_BEFORE_SPEECH_REQUEST: PASS"
