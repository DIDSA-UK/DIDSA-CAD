# After a failed test on an Android emulator: what the system says about the app and its web view. The test stays failed.
adb logcat -d -b all -v time > /tmp/logcat.txt
echo "--- ended or killed"
grep -aE "am_proc_died|am_kill|am_crash|am_anr|lowmemorykiller|lmkd|FATAL|Fatal signal|has died|[Rr]ender process|RenderProcess|OutOfMemory|crash_dump" /tmp/logcat.txt | tail -60
echo "--- crash"
adb logcat -d -b crash -v time | tail -80
echo "--- memory"
adb shell dumpsys meminfo | grep -aE "Total RAM|Free RAM|Used RAM|Lost RAM"
exit 1
