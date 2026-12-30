#!/usr/bin/env bash
# Boot the `haven_phone` emulator the Android suites look for, headless, on a Linux runner with KVM.
set -euo pipefail
# The suites name the Mac's own SDK and JDK folders; here those names lead to this machine's.
sudo mkdir -p /opt/homebrew/share /opt/homebrew/opt
sudo ln -sfn "$ANDROID_HOME" /opt/homebrew/share/android-commandlinetools
sudo ln -sfn "$JAVA_HOME" /opt/homebrew/opt/openjdk@17
API=36; IMG="system-images;android-$API;google_apis;x86_64"
echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
sudo udevadm control --reload-rules; sudo udevadm trigger --name-match=kvm
sdkmanager --install emulator platform-tools "$IMG" >/dev/null
echo no | avdmanager create avd --force -n haven_phone -k "$IMG" -d pixel_7 >/dev/null
cfg="${ANDROID_AVD_HOME:-${ANDROID_USER_HOME:-$HOME/.android}/avd}/haven_phone.avd/config.ini"
[ -f "$cfg" ] || cfg="$(find "$HOME" -path '*haven_phone.avd/config.ini' 2>/dev/null | head -1)"
printf 'hw.ramSize=4096\ndisk.dataPartition.size=6G\nhw.keyboard=yes\n' >> "$cfg"
nohup "$ANDROID_HOME/emulator/emulator" -avd haven_phone -port "${EMU_PORT:-5554}" -no-window -gpu swiftshader_indirect -no-snapshot -noaudio -no-boot-anim -camera-back none \
  > "$RUNNER_TEMP/emulator.log" 2>&1 &
adb="$ANDROID_HOME/platform-tools/adb"
timeout 300 "$adb" wait-for-device
for _ in $(seq 1 150); do [ "$("$adb" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break; sleep 2; done
[ "$("$adb" shell getprop sys.boot_completed | tr -d '\r')" = 1 ] || { tail -40 "$RUNNER_TEMP/emulator.log"; exit 1; }
"$adb" shell settings put global hide_error_dialogs 1
for s in window_animation_scale transition_animation_scale animator_duration_scale; do "$adb" shell settings put global "$s" 0; done
"$adb" devices
