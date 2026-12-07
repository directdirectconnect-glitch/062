set -euo pipefail
adb install -r app/build/outputs/apk/debug/app-debug.apk
trap 'adb logcat -d -v time > emulator-full.log; adb logcat -d -b crash > emulator-crash.log' EXIT
adb shell am force-stop com.example.english1000.offlinevoskqa
adb logcat -c
adb shell am start -W -n com.example.english1000.offlinevoskqa/com.example.english1000.MainActivity | tee emulator-start.log
grep -Eq "^Status: ok" emulator-start.log
grep -Eq "^LaunchState: COLD" emulator-start.log
pid=""
for attempt in $(seq 1 10); do
  pid=$(adb shell pidof com.example.english1000.offlinevoskqa | tr -d '\r')
  if [ -n "$pid" ]; then
    echo "Cold start PID observed after attempt $attempt: $pid"
    break
  fi
  sleep 0.5
done
test -n "$pid" || { echo "FAIL: no PID within 5 seconds after cold start"; exit 1; }
echo "Cold start PID: $pid"
for i in $(seq 1 20); do
  sleep 1
  current=$(adb shell pidof com.example.english1000.offlinevoskqa | tr -d '\r')
  test "$current" = "$pid" || { echo "FAIL: cold start PID changed at second $i"; exit 1; }
done
adb logcat -d -b crash > emulator-crash.log
if grep -E 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SIGABRT' emulator-crash.log; then exit 1; fi
echo "EMULATOR_COLD_START_20_SECONDS: PASS"
adb shell uiautomator dump /sdcard/englishwords-ui.xml
adb shell cat /sdcard/englishwords-ui.xml > emulator-home-ui.xml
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
adb shell uiautomator dump /sdcard/englishwords-learn-ui.xml
adb shell cat /sdcard/englishwords-learn-ui.xml > emulator-learn-ui.xml
python3 - <<'PY'
import xml.etree.ElementTree as ET

root = ET.parse("emulator-learn-ui.xml").getroot()
texts = " ".join(
    node.attrib.get("text", "") + " " + node.attrib.get("content-desc", "")
    for node in root.iter("node")
)
has_learn_title = any(label in texts for label in ("Учить слова", "Learn words"))
has_start_control = any(label in texts for label in ("Начать обучение", "Start learning"))
if not has_learn_title or not has_start_control:
    print("LEARN_UI_TEXT:", texts)
    raise SystemExit("FAIL: lesson page title or Start learning control not found")
print("EMULATOR_LEARN_SCREEN_UI: PASS")
PY

for i in $(seq 1 30); do
  sleep 1
  current=$(adb shell pidof com.example.english1000.offlinevoskqa | tr -d '\r')
  test "$current" = "$pid" || {
    echo "FAIL: learn-screen PID changed at second $i (expected $pid, got ${current:-<none>})"
    exit 1
  }
done

adb logcat -d -v time > emulator-full.log
grep "EnglishWordsVoice" emulator-full.log || true
adb logcat -d -b crash > emulator-crash.log
if grep -E 'FATAL EXCEPTION|Fatal signal|SIGSEGV|SIGABRT' emulator-crash.log; then
  cat emulator-crash.log
  exit 1
fi
echo "EMULATOR_LEARN_SCREEN_SAME_PID_30_SECONDS: PASS"
echo "EMULATOR_LEARN_SCREEN_30_SECONDS: PASS"
