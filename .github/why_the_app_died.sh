# After a failed test on an Android emulator, or one that hung: what the system says about the app and its web view. The test stays failed.
adb logcat -d -b all -v time > /tmp/logcat.txt
echo "--- ended or killed"
grep -aE "am_proc_died|am_kill|am_crash|am_anr|lowmemorykiller|lmkd|FATAL|Fatal signal|has died|[Rr]ender process|RenderProcess|OutOfMemory|crash_dump" /tmp/logcat.txt | tail -60
echo "--- crash"
adb logcat -d -b crash -v time | tail -80
echo "--- the app and its web view, last lines"
grep -aE "flutter|chromium|cr_|WebView|didsa_cad" /tmp/logcat.txt | tail -120
echo "--- still running, and what its threads do (for one that hangs)"
adb root > /dev/null 2>&1; sleep 3; adb wait-for-device
adb shell ps -A | grep -aE "didsa|webview|sandboxed"
app=$(adb shell pidof uk.snail_shell.didsa_cad_client | tr -d '\r')
if [ -n "$app" ]; then adb shell debuggerd -b $app | head -150; fi
echo "--- memory"
adb shell dumpsys meminfo | grep -aE "Total RAM|Free RAM|Used RAM|Lost RAM"
exit 1
