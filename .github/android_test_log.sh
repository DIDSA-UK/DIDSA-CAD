# After a failed or stuck test on an Android emulator: what the system says about the app. The test stays failed.
#
# Seen in Dec 2026, both from a new emulator still setting itself up, and neither from the app (see quiet_android_emulator.sh):
#   "depends on provider com.google.android.gms/... in dying proc": Play services restarted, and Android ended the app with it.
#   wm_relaunch_resume_activity ... 80000000: the system's theme changed, and the app's screen was made anew. The test waits for the old one.
adb logcat -d -b all -v time | grep -aEv "AppsFilter|libminijail|cr_Cronet" > /tmp/logcat.txt
echo "--- ended, killed or made anew"
grep -aE "am_proc_died|am_kill|am_crash|am_anr|relaunch|FATAL|Fatal signal|has died|[Rr]ender process|OutOfMemory" /tmp/logcat.txt | tail -60
echo "--- crash"
adb logcat -d -b crash -v time | tail -80
echo "--- the app, last lines"
grep -aE "flutter|WEBVIEW|chromium|didsa_cad" /tmp/logcat.txt | tail -120
echo "--- memory"
adb shell dumpsys meminfo | grep -aE "Total RAM|Free RAM|Used RAM|Lost RAM"
exit 1
