# Other colours on the phone, as another wallpaper gives them, must not start the app anew: whatever was not saved would be gone.
#   sh android_theme_test.sh app-debug.apk
# Android calls such a change "assets paths" (80000000 in its log, -2147483648 as a number). AndroidManifest.xml has to name it.
app=uk.snail_shell.didsa_cad_client
events() { adb logcat -d -b events | grep -aE "configuration_changed|wm_relaunch|wm_on_(create|destroy)_called|am_proc_died|am_kill"; }
adb logcat -G 16M
adb install -r "$1" || exit 1
adb shell am start -W -n $app/.MainActivity || exit 1
sleep 15
before=$(adb shell pidof $app)
adb logcat -c -b events
for colour in FF3300 0033FF; do
  adb shell "settings put secure theme_customization_overlay_packages '{\"android.theme.customization.system_palette\":\"$colour\",\"android.theme.customization.accent_color\":\"$colour\",\"android.theme.customization.color_source\":\"preset\"}'"
  sleep 15
done
echo "--- what the system did"
events
events > /tmp/theme.txt
if ! grep -aE "configuration_changed.*-2147483648|configuration_changed.*80000000|relaunch.*80000000" /tmp/theme.txt >/dev/null; then
  echo "The colours did not change, so this shows nothing."
  exit 1
fi
if grep -aE "relaunch|destroy" /tmp/theme.txt | grep -a "$app" || [ "$before" != "$(adb shell pidof $app)" ]; then
  echo "THE APP STARTED ANEW when the colours changed"
  exit 1
fi
echo "The app went on as it was."
