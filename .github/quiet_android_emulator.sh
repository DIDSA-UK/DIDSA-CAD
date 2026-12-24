# Before the tests on a new Android emulator. In its first minutes Google's own apps update and restart themselves, and the system's theme is
# put together. Android then ends other apps, or makes their screens anew: see android_test_log.sh. None of them has a part in the tests; the
# web view (com.google.android.webview) is another app, and stays.
adb logcat -G 16M
for app in com.google.android.gms com.google.android.googlequicksearchbox com.android.chrome com.android.vending; do
  adb shell pm disable-user --user 0 $app || true
done
# Until nothing has been relaunched, killed or changed for 20 seconds; 3 minutes at most.
for i in $(seq 9); do
  adb logcat -c -b events
  sleep 20
  changes=$(adb logcat -d -b events | grep -acE "am_proc_died|am_kill|relaunch|configuration_changed" || true)
  echo "settling: $changes changes in 20 s"
  [ "$changes" = 0 ] && break
done
exit 0
