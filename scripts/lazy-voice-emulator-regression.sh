#!/bin/sh
set -eu

: > emulator-start.log
: > emulator-home-ui.xml
: > emulator-learn-ui.xml
: > emulator-speech-ui.xml
: > emulator-speech-request.log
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

# Merely opening the Learn screen must not initialize the lazy voice engine.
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
if grep -E 'LAZY_VITS_INIT_BEGIN|VITS_CREATE_BEGIN|VITS_GENERATE_BEGIN' emulator-full.log; then
  echo "FAIL: lazy voice initialized before Start learning was requested"
  exit 1
fi
echo "LAZY_CANDIDATE_LEARN_SCREEN_SAME_PID_30_SECONDS: PASS"
echo "LAZY_VITS_NOT_INITIALIZED_DURING_IDLE_LEARN_SCREEN: PASS"

# Start an actual learning session. This is the first action allowed to request speech.
adb shell input keyevent 24 || true
python3 - <<'PY'
import re, subprocess, xml.etree.ElementTree as ET
subprocess.run(["adb", "shell", "uiautomator", "dump", "/sdcard/englishwords-speech.xml"], check=True)
subprocess.run(["adb", "shell", "cat", "/sdcard/englishwords-speech.xml"],
               stdout=open("emulator-speech-ui.xml", "w"), check=True)
root = ET.parse("emulator-speech-ui.xml").getroot()
nodes = [(e.attrib.get("text", ""), e.attrib.get("bounds", "")) for e in root.iter("node")]
target = next(((text, bounds) for text, bounds in nodes
               if text in ("Начать обучение", "Start learning")), None)
if target is None:
    print("SPEECH_UI_NODES:", nodes)
    raise SystemExit("FAIL: Start learning button not found for explicit speech request")
coords = [int(v) for v in re.findall("[0-9]+", target[1])]
subprocess.run(["adb", "shell", "input", "tap", str((coords[0]+coords[2])//2),
                str((coords[1]+coords[3])//2)], check=True)
print("START_LEARNING_TAPPED:", target[0])
PY

speech_pid="$(adb shell pidof "$PKG" | tr -d '\r')"
test "$speech_pid" = "$pid" || {
  echo "FAIL: app PID changed immediately after Start learning (expected $pid, got ${speech_pid:-<none>})"
  exit 1
}
echo "SPEECH_REQUEST_PID=$speech_pid"

completed=0
for i in $(seq 1 50); do
  sleep 1
  current="$(adb shell pidof "$PKG" | tr -d '\r')"
  test "$current" = "$pid" || {
    echo "FAIL: speech-request PID changed at second $i (expected $pid, got ${current:-<none>})"
    exit 1
  }
  adb logcat -d -v time > emulator-speech-request.log
  if [ "$i" -ge 20 ] && grep -q 'LAZY_VITS_INIT_BEGIN' emulator-speech-request.log && \
     grep -q 'LAZY_VITS_INIT_END ready=true' emulator-speech-request.log; then
    if python3 - <<'PY'
import re, sys
log = open("emulator-speech-request.log", encoding="utf-8", errors="replace").read()
completed = {"en": 0, "ru": 0}
last_cycle_complete = {"en": False, "ru": False}
incomplete_cycles = []
current = None
cycle = None

for line in log.splitlines():
    created = re.search(r"VITS_CREATE_OK language=(en|ru)", line)
    if created:
        if current is not None:
            incomplete_cycles.append({
                "language": current,
                "reason": "next model was created before prior model release"
            })
        current = created.group(1)
        cycle = {"generates": 0, "writes": 0, "audio_released": False}
        last_cycle_complete[current] = False
        continue

    if current is None:
        continue
    if "VITS_GENERATE_OK" in line:
        cycle["generates"] += 1
    elif "AUDIOTRACK_WRITE_OK" in line:
        cycle["writes"] += 1
    elif "AUDIOTRACK_RELEASED" in line:
        cycle["audio_released"] = True

    released = re.search(r"VITS_RELEASE language=(en|ru)", line)
    if released:
        language = released.group(1)
        if language != current:
            incomplete_cycles.append({
                "language": current,
                "reason": "release language does not match active model"
            })
            current = None
            cycle = None
            continue
        ok = cycle["generates"] > 0 and cycle["writes"] > 0 and cycle["audio_released"]
        if ok:
            completed[language] += 1
        else:
            incomplete_cycles.append({
                "language": language,
                "reason": "model released without generation, AudioTrack write and AudioTrack release",
                **cycle
            })
        last_cycle_complete[language] = ok
        current = None
        cycle = None

# A model still active at the end of the current log is not yet a PASS.
open_cycle = None
if current is not None:
    open_cycle = {"language": current, **cycle}

ok = (completed["en"] > 0 and completed["ru"] > 0
      and last_cycle_complete["en"] and last_cycle_complete["ru"]
      and not incomplete_cycles and open_cycle is None)
if not ok:
    print("VOICE_LIFECYCLE_EVIDENCE:", {
        "completed_cycles": completed,
        "latest_cycle_complete": last_cycle_complete,
        "incomplete_cycles": incomplete_cycles,
        "open_cycle_waiting_for_release": open_cycle
    })
    sys.exit(1)
print("EN_RU_VITS_AUDIOTRACK_AND_LIFECYCLE_EVIDENCE: PASS")
PY
    then
      completed=1
      break
    fi
  fi
done

if [ "$completed" -ne 1 ]; then
  echo "FAIL: EN/RU VITS generation and AudioTrack writes did not complete while the same PID survived"
  tail -n 120 emulator-speech-request.log || true
  exit 1
fi

adb logcat -d -v time > emulator-full.log
adb logcat -d -b crash > emulator-crash.log
if grep -E 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SIGABRT' emulator-crash.log; then
  cat emulator-crash.log
  exit 1
fi
echo "LAZY_VITS_SPEECH_REQUEST_SAME_PID_20_SECONDS: PASS"
echo "LAZY_VITS_EN_RU_PCM_PLAYBACK: PASS"
