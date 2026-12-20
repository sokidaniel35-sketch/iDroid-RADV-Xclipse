
#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the Android app (app/) into build/apk/idroid.apk with the SDK's command line
# tools (no Gradle). The app carries ikernel (build/android/ikernel, scripts/build.sh) as
# a native library: the one place in a package an app may execute a file from.
# Debuggable, so that run-as can put the firmware into its data directory.

set -e

cd "$(dirname "$0")/.."

SDK="${ANDROID_HOME:-$HOME/dev/env/android-sdk}"
BT="$SDK/build-tools/$(ls "$SDK/build-tools" | sort -V | tail -1)"
JAR="$SDK/platforms/android-37.0/android.jar"

[ -f "$JAR" ] || JAR="$SDK/platforms/android-37/android.jar"
[ -f "$JAR" ] || {
  echo "Install Android SDK Platform 37" >&2
  exit 1
}

O=build/apk

# Application version.

if [ -z "$VERSION_NAME" ]; then
  VERSION_NAME="$(git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null | sed 's/^v//')"

  [ -n "$VERSION_NAME" ] || {
    VERSION_NAME=0.0-unknown
    echo "build-apk.sh: no git tag: version $VERSION_NAME"
  }
fi

if [ -z "$VERSION_CODE" ]; then
  VERSION_CODE="$(git rev-list --count HEAD 2>/dev/null)"

  [ -n "$VERSION_CODE" ] || {
    VERSION_CODE=1
    echo "build-apk.sh: no git history: version code 1"
  }
fi

# Android SDK tools.

tool() {
  for cand in "$1" "$1.bat" "$1.exe"; do
    if [ -f "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done

  echo "build-apk.sh: no $1" >&2
  return 1
}

D8="$(tool "$BT/d8")"
APKSIGNER="$(tool "$BT/apksigner")"

command -v zip >/dev/null || {
  echo "build-apk.sh: no zip: it packs the APK" >&2
  exit 1
}

# Prepare build directories.

rm -rf "$O"

mkdir -p \
  "$O/classes" \
  "$O/hidden-classes" \
  "$O/dex" \
  "$O/gen"

# Compile Android resources.

"$BT/aapt2" compile --dir app/res -o "$O/res.zip"

"$BT/aapt2" link \
  --debug-mode \
  -o "$O/base.apk" \
  -I "$JAR" \
  --manifest app/AndroidManifest.xml \
  --java "$O/gen" \
  --version-code "$VERSION_CODE" \
  --version-name "$VERSION_NAME" \
  "$O/res.zip"

# Compile hidden Android API stubs.

if [ -d app/hidden-api ]; then
  javac --release 8 -Xlint:-options \
    -cp "$JAR" \
    -d "$O/hidden-classes" \
    $(find app/hidden-api -name '*.java')
fi

# Compile application Java sources.

RUNTIME_JARS="$(ls app/libs/runtime/*.jar 2>/dev/null || true)"

JAVAC_CP="$JAR:$O/hidden-classes"

for rj in $RUNTIME_JARS; do
  JAVAC_CP="$JAVAC_CP:$rj"
done

javac --release 8 -Xlint:-options \
  -cp "$JAVAC_CP" \
  -d "$O/classes" \
  $(find app/src "$O/gen" -name '*.java')

# Convert Java classes to DEX.

find "$O/classes" -name '*.class' > "$O/dex-args.txt"

for rj in $RUNTIME_JARS; do
  printf '%s\n' "$rj" >> "$O/dex-args.txt"
done

"$D8" \
  --lib "$JAR" \
  --min-api 26 \
  --output "$O/dex" \
  "@$O/dex-args.txt"

if [ -x "$BT/dexdump" ] &&
   "$BT/dexdump" "$O/dex/classes.dex" |
   grep -qE "Class descriptor.*Landroid/(net/wifi/IWifiManager|bluetooth/IBluetoothManager|app/IActivityManager)"; then

  echo "build-apk.sh: compile-only hidden-api stub leaked into classes.dex" >&2
  exit 1
fi

(cd "$O/dex" && zip -q -j ../base.apk classes.dex)

# Android native libraries.

mkdir -p "$O/lib/arm64-v8a"

cp build/android/ikernel "$O/lib/arm64-v8a/libikernel.so"

# Display libraries.

NDK="${ANDROID_NDK:-$SDK/ndk/29.0.14206865}"

CC="$NDK/toolchains/llvm/prebuilt/$(ls "$NDK/toolchains/llvm/prebuilt" | head -1)/bin/aarch64-linux-android29-clang"

"$CC" -O2 -Wall -Wextra -shared -fPIC \
  -o "$O/lib/arm64-v8a/libidroidpanel.so" \
  app/jni/display.c \
  app/jni/video.c \
  -landroid -lnativewindow -llog -ldl

"$CC" -O2 -Wall -Wextra -fPIE -pie \
  -o "$O/lib/arm64-v8a/libidroidrelay.so" \
  tools/display-relay.c

(
  cd "$O"

  zip -q base.apk \
    lib/arm64-v8a/libikernel.so \
    lib/arm64-v8a/libidroidpanel.so \
    lib/arm64-v8a/libidroidrelay.so
)

# GPU host libraries.
# These libraries are independent of the Metal bundle.

if [ -f build/gpu/host/bin/gpu-host ] &&
   [ -f build/gpu/host/lib/libreims_vgpu.so ] &&
   [ -f build/gpu/host/bin/reims-vgpu-compile ]; then

  STRIP="$(dirname "$CC")/llvm-strip"

  "$STRIP" -o "$O/lib/arm64-v8a/libgpuhost.so" \
    build/gpu/host/bin/gpu-host

  "$STRIP" -o "$O/lib/arm64-v8a/libreims_vgpu.so" \
    build/gpu/host/lib/libreims_vgpu.so

  "$STRIP" -o "$O/lib/arm64-v8a/libreims_vgpu_compile.so" \
    build/gpu/host/bin/reims-vgpu-compile

  (
    cd "$O"

    zip -q base.apk \
      lib/arm64-v8a/libgpuhost.so \
      lib/arm64-v8a/libreims_vgpu.so \
      lib/arm64-v8a/libreims_vgpu_compile.so
  )

else
  echo "build-apk.sh: GPU host unavailable"
fi

# Metal bundles.
# Their absence must not prevent Vulkan drivers from being packaged.

GPU_ASSETS=""

if [ -d build/gpu/bundle/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu"

  cp -R build/gpu/bundle/reims-graphics.bundle "$O/assets/gpu/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu"
fi

# Apple Watch bundle.

if [ -d build/gpu/bundle-watch/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu-watch"

  cp -R build/gpu/bundle-watch/reims-graphics.bundle "$O/assets/gpu-watch/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu-watch"
fi

# macOS Metal bundle.

if [ -d build/gpu/bundle-mac/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu-mac"

  cp -R build/gpu/bundle-mac/reims-graphics.bundle "$O/assets/gpu-mac/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu-mac"
fi

if [ -n "$GPU_ASSETS" ]; then
  (
    cd "$O"

    zip -q -r base.apk $GPU_ASSETS
  )
fi

# Vulkan drivers.
# This section is independent of the Metal bundles and GPU host.

if [ -f build/gpu/driver/libidroid_vulkan.so ]; then

  cp build/gpu/driver/*.so "$O/lib/arm64-v8a/"

  DRIVER_LIBS="$(cd build/gpu/driver && ls *.so | sed 's|^|lib/arm64-v8a/|')"

  (
    cd "$O"

    zip -q base.apk $DRIVER_LIBS
  )

  if [ ! -f build/gpu/driver/libvulkan_radeon.so ]; then
    echo "build-apk.sh: RADV-Xclipse library was not generated" >&2
    exit 1
  fi

  echo "build-apk.sh: Vulkan driver libraries packaged"

else
  echo "build-apk.sh: no Vulkan adapter: driver unavailable" >&2
  exit 1
fi

# Firmware preparation.

if command -v go >/dev/null; then

  scripts/build-fwprep.sh android

  cp build/android/fwprep "$O/lib/arm64-v8a/libfwprep.so"

  (
    cd "$O"

    zip -q base.apk lib/arm64-v8a/libfwprep.so
  )

  # Go and module licenses.

  MODS="$(go env GOMODCACHE)"

  mkdir -p "$O/assets"

  {
    echo "== Go $(go env GOVERSION)"

    go_lic=""

    for cand in \
      "$(go env GOROOT)/LICENSE" \
      /usr/share/licenses/golang/LICENSE \
      /usr/share/doc/golang/copyright; do

      if [ -f "$cand" ]; then
        go_lic="$cand"
        break
      fi
    done

    if [ -n "$go_lic" ]; then
      cat "$go_lic"
    else
      echo "(Go BSD-3-Clause license: https://go.dev/LICENSE)"
    fi

    echo

    go version -m build/android/fwprep |
      awk '$1 == "dep" { print $2, $3 }' |
      while read -r mod ver; do

        dir="$MODS/$(echo "$mod" | sed 's/[A-Z]/!&/g' | tr 'A-Z' 'a-z')@$ver"

        lic="$(ls "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/UNLICENSE* 2>/dev/null | head -1)"

        echo "== $mod $ver"

        if [ -n "$lic" ]; then
          cat "$lic"
        else
          echo "(no license file: https://pkg.go.dev/$mod@$ver)"
        fi

        echo
      done

  } > "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )

else
  echo "build-apk.sh: no Go: firmware preparation unavailable"
fi

# GPU host licenses.

if [ -f "$O/lib/arm64-v8a/libreims_vgpu.so" ]; then

  if [ ! -s build/gpu/host/LICENSES.txt ]; then
    echo "build-apk.sh: missing build/gpu/host/LICENSES.txt" >&2
    exit 1
  fi

  mkdir -p "$O/assets"

  cat build/gpu/host/LICENSES.txt >> "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )
fi

# Vulkan driver licenses.

if [ -f "$O/lib/arm64-v8a/libidroid_vulkan.so" ]; then

  if [ -f build/gpu/driver/LICENSES.txt ]; then

    mkdir -p "$O/assets"

    cat build/gpu/driver/LICENSES.txt >> "$O/assets/NOTICES.txt"

    (
      cd "$O"

      zip -q base.apk assets/NOTICES.txt
    )
  fi
fi

# App library licenses.

if [ -f app/libs/LICENSES.txt ]; then

  mkdir -p "$O/assets"

  cat app/libs/LICENSES.txt >> "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )
fi

# Camera firmware.

if [ -f build/camera/ISP.mediacapture ]; then

  mkdir -p "$O/assets/camera"

  cp build/camera/ISP.mediacapture "$O/assets/camera/"

  (
    cd "$O"

    zip -q base.apk assets/camera/ISP.mediacapture
  )

else
  echo "build-apk.sh: no build/camera/ISP.mediacapture: guest camera unavailable"
fi

# Audio driver.

if [ -f build/guest-audio/iDroidAudio.driver/iDroidAudio ]; then

  mkdir -p "$O/assets/audio"

  cp -R build/guest-audio/iDroidAudio.driver "$O/assets/audio/"

  (
    cd "$O"

    zip -q -r base.apk assets/audio
  )

else
  echo "build-apk.sh: no build/guest-audio: iOS will have no sound device"
fi

# Gamepad plugin.

if [ -f build/guest-gamepad/GamepadOutput.plugin/GamepadOutput ]; then

  mkdir -p "$O/assets/gamepad"

  cp -R build/guest-gamepad/GamepadOutput.plugin "$O/assets/gamepad/"

  (
    cd "$O"

    zip -q -r base.apk assets/gamepad
  )
fi

# macOS audio driver.

if [ -f build/guest-audio-mac/iDroidAudio.driver/Contents/MacOS/iDroidAudio ]; then

  mkdir -p "$O/assets/audio-mac"

  cp -R build/guest-audio-mac/iDroidAudio.driver "$O/assets/audio-mac/"

  (
    cd "$O"

    zip -q -r base.apk assets/audio-mac
  )

else
  echo "build-apk.sh: no build/guest-audio-mac: macOS will have no sound device"
fi

# Guest daemons.

mkdir -p "$O/assets/daemons"

for daemon in \
  build/guest-installer/idroid-installd \
  build/guest-installer/idroid-pkgclient \
  build/guest-installer/idroid-map-snapshot.dylib \
  build/guest-installer/idroid-sensors.dylib \
  build/guest-dns/idroid-dns \
  build/guest-location/idroid-location; do

  if [ -f "$daemon" ]; then
    cp "$daemon" "$O/assets/daemons/"
  else
    echo "build-apk.sh: no $daemon"
  fi

done

(
  cd "$O"

  zip -q -r base.apk assets/daemons
)

# macOS daemons.

mkdir -p "$O/assets/daemons-mac"

if [ -f build/guest-dns/idroid-dns-mac ]; then
  cp build/guest-dns/idroid-dns-mac "$O/assets/daemons-mac/idroid-dns"
else
  echo "build-apk.sh: no build/guest-dns/idroid-dns-mac"
fi

if [ -f build/guest-installer/idroid-mac-input ]; then
  cp build/guest-installer/idroid-mac-input "$O/assets/daemons-mac/"
else
  echo "build-apk.sh: no build/guest-installer/idroid-mac-input"
fi

(
  cd "$O"

  zip -q -r base.apk assets/daemons-mac
)

# Shared guest files.

if [ -d build/guest-installer/share ]; then

  mkdir -p "$O/assets/share"

  cp -R build/guest-installer/share/Payload "$O/assets/share/"

  (
    cd "$O"

    zip -q -r base.apk assets/share
  )
fi

# App license.

mkdir -p "$O/assets"

cp LICENSE "$O/assets/LICENSE"

(
  cd "$O"

  zip -q base.apk assets/LICENSE
)

# Align APK.

"$BT/zipalign" -f 4 "$O/base.apk" "$O/aligned.apk"

# Sign APK.

KS=build/debug.keystore

[ -f "$KS" ] || keytool -genkeypair \
  -keystore "$KS" \
  -storepass android \
  -keypass android \
  -alias debug \
  -keyalg RSA \
  -keysize 2048 \
  -validity 10000 \
  -dname "CN=iDroid debug" >/dev/null 2>&1

"$APKSIGNER" sign \
  --ks "$KS" \
  --ks-pass pass:android \
  --key-pass pass:android \
  --out "$O/idroid.apk" \
  "$O/aligned.apk"

ls -l "$O/idroid.apk"

echo "build-apk.sh: version $VERSION_NAME ($VERSION_CODE)"
#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later

# Builds the Android app (app/) into build/apk/idroid.apk with the SDK's command line
# tools (no Gradle). The app carries ikernel (build/android/ikernel, scripts/build.sh) as
# a native library: the one place in a package an app may execute a file from.
# Debuggable, so that run-as can put the firmware into its data directory.

set -e

cd "$(dirname "$0")/.."

SDK="${ANDROID_HOME:-$HOME/dev/env/android-sdk}"
BT="$SDK/build-tools/$(ls "$SDK/build-tools" | sort -V | tail -1)"
JAR="$SDK/platforms/android-37.0/android.jar"

[ -f "$JAR" ] || JAR="$SDK/platforms/android-37/android.jar"
[ -f "$JAR" ] || {
  echo "Install Android SDK Platform 37" >&2
  exit 1
}

O=build/apk

# Application version.

if [ -z "$VERSION_NAME" ]; then
  VERSION_NAME="$(git describe --tags --match 'v[0-9]*' --dirty 2>/dev/null | sed 's/^v//')"

  [ -n "$VERSION_NAME" ] || {
    VERSION_NAME=0.0-unknown
    echo "build-apk.sh: no git tag: version $VERSION_NAME"
  }
fi

if [ -z "$VERSION_CODE" ]; then
  VERSION_CODE="$(git rev-list --count HEAD 2>/dev/null)"

  [ -n "$VERSION_CODE" ] || {
    VERSION_CODE=1
    echo "build-apk.sh: no git history: version code 1"
  }
fi

# Android SDK tools.

tool() {
  for cand in "$1" "$1.bat" "$1.exe"; do
    if [ -f "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done

  echo "build-apk.sh: no $1" >&2
  return 1
}

D8="$(tool "$BT/d8")"
APKSIGNER="$(tool "$BT/apksigner")"

command -v zip >/dev/null || {
  echo "build-apk.sh: no zip: it packs the APK" >&2
  exit 1
}

# Prepare build directories.

rm -rf "$O"

mkdir -p \
  "$O/classes" \
  "$O/hidden-classes" \
  "$O/dex" \
  "$O/gen"

# Compile Android resources.

"$BT/aapt2" compile --dir app/res -o "$O/res.zip"

"$BT/aapt2" link \
  --debug-mode \
  -o "$O/base.apk" \
  -I "$JAR" \
  --manifest app/AndroidManifest.xml \
  --java "$O/gen" \
  --version-code "$VERSION_CODE" \
  --version-name "$VERSION_NAME" \
  "$O/res.zip"

# Compile hidden Android API stubs.

if [ -d app/hidden-api ]; then
  javac --release 8 -Xlint:-options \
    -cp "$JAR" \
    -d "$O/hidden-classes" \
    $(find app/hidden-api -name '*.java')
fi

# Compile application Java sources.

RUNTIME_JARS="$(ls app/libs/runtime/*.jar 2>/dev/null || true)"

JAVAC_CP="$JAR:$O/hidden-classes"

for rj in $RUNTIME_JARS; do
  JAVAC_CP="$JAVAC_CP:$rj"
done

javac --release 8 -Xlint:-options \
  -cp "$JAVAC_CP" \
  -d "$O/classes" \
  $(find app/src "$O/gen" -name '*.java')

# Convert Java classes to DEX.

find "$O/classes" -name '*.class' > "$O/dex-args.txt"

for rj in $RUNTIME_JARS; do
  printf '%s\n' "$rj" >> "$O/dex-args.txt"
done

"$D8" \
  --lib "$JAR" \
  --min-api 26 \
  --output "$O/dex" \
  "@$O/dex-args.txt"

if [ -x "$BT/dexdump" ] &&
   "$BT/dexdump" "$O/dex/classes.dex" |
   grep -qE "Class descriptor.*Landroid/(net/wifi/IWifiManager|bluetooth/IBluetoothManager|app/IActivityManager)"; then

  echo "build-apk.sh: compile-only hidden-api stub leaked into classes.dex" >&2
  exit 1
fi

(cd "$O/dex" && zip -q -j ../base.apk classes.dex)

# Android native libraries.

mkdir -p "$O/lib/arm64-v8a"

cp build/android/ikernel "$O/lib/arm64-v8a/libikernel.so"

# Display libraries.

NDK="${ANDROID_NDK:-$SDK/ndk/29.0.14206865}"

CC="$NDK/toolchains/llvm/prebuilt/$(ls "$NDK/toolchains/llvm/prebuilt" | head -1)/bin/aarch64-linux-android29-clang"

"$CC" -O2 -Wall -Wextra -shared -fPIC \
  -o "$O/lib/arm64-v8a/libidroidpanel.so" \
  app/jni/display.c \
  app/jni/video.c \
  -landroid -lnativewindow -llog -ldl

"$CC" -O2 -Wall -Wextra -fPIE -pie \
  -o "$O/lib/arm64-v8a/libidroidrelay.so" \
  tools/display-relay.c

(
  cd "$O"

  zip -q base.apk \
    lib/arm64-v8a/libikernel.so \
    lib/arm64-v8a/libidroidpanel.so \
    lib/arm64-v8a/libidroidrelay.so
)

# GPU host libraries.
# These libraries are independent of the Metal bundle.

if [ -f build/gpu/host/bin/gpu-host ] &&
   [ -f build/gpu/host/lib/libreims_vgpu.so ] &&
   [ -f build/gpu/host/bin/reims-vgpu-compile ]; then

  STRIP="$(dirname "$CC")/llvm-strip"

  "$STRIP" -o "$O/lib/arm64-v8a/libgpuhost.so" \
    build/gpu/host/bin/gpu-host

  "$STRIP" -o "$O/lib/arm64-v8a/libreims_vgpu.so" \
    build/gpu/host/lib/libreims_vgpu.so

  "$STRIP" -o "$O/lib/arm64-v8a/libreims_vgpu_compile.so" \
    build/gpu/host/bin/reims-vgpu-compile

  (
    cd "$O"

    zip -q base.apk \
      lib/arm64-v8a/libgpuhost.so \
      lib/arm64-v8a/libreims_vgpu.so \
      lib/arm64-v8a/libreims_vgpu_compile.so
  )

else
  echo "build-apk.sh: GPU host unavailable"
fi

# Metal bundles.
# Their absence must not prevent Vulkan drivers from being packaged.

GPU_ASSETS=""

if [ -d build/gpu/bundle/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu"

  cp -R build/gpu/bundle/reims-graphics.bundle "$O/assets/gpu/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu"
fi

# Apple Watch bundle.

if [ -d build/gpu/bundle-watch/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu-watch"

  cp -R build/gpu/bundle-watch/reims-graphics.bundle "$O/assets/gpu-watch/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu-watch"
fi

# macOS Metal bundle.

if [ -d build/gpu/bundle-mac/reims-graphics.bundle ]; then
  mkdir -p "$O/assets/gpu-mac"

  cp -R build/gpu/bundle-mac/reims-graphics.bundle "$O/assets/gpu-mac/"

  GPU_ASSETS="$GPU_ASSETS assets/gpu-mac"
fi

if [ -n "$GPU_ASSETS" ]; then
  (
    cd "$O"

    zip -q -r base.apk $GPU_ASSETS
  )
fi

# Vulkan drivers.
# This section is independent of the Metal bundles and GPU host.

if [ -f build/gpu/driver/libidroid_vulkan.so ]; then

  cp build/gpu/driver/*.so "$O/lib/arm64-v8a/"

  DRIVER_LIBS="$(cd build/gpu/driver && ls *.so | sed 's|^|lib/arm64-v8a/|')"

  (
    cd "$O"

    zip -q base.apk $DRIVER_LIBS
  )

  if [ ! -f build/gpu/driver/libvulkan_radeon.so ]; then
    echo "build-apk.sh: RADV-Xclipse library was not generated" >&2
    exit 1
  fi

  echo "build-apk.sh: Vulkan driver libraries packaged"

else
  echo "build-apk.sh: no Vulkan adapter: driver unavailable" >&2
  exit 1
fi

# Firmware preparation.

if command -v go >/dev/null; then

  scripts/build-fwprep.sh android

  cp build/android/fwprep "$O/lib/arm64-v8a/libfwprep.so"

  (
    cd "$O"

    zip -q base.apk lib/arm64-v8a/libfwprep.so
  )

  # Go and module licenses.

  MODS="$(go env GOMODCACHE)"

  mkdir -p "$O/assets"

  {
    echo "== Go $(go env GOVERSION)"

    go_lic=""

    for cand in \
      "$(go env GOROOT)/LICENSE" \
      /usr/share/licenses/golang/LICENSE \
      /usr/share/doc/golang/copyright; do

      if [ -f "$cand" ]; then
        go_lic="$cand"
        break
      fi
    done

    if [ -n "$go_lic" ]; then
      cat "$go_lic"
    else
      echo "(Go BSD-3-Clause license: https://go.dev/LICENSE)"
    fi

    echo

    go version -m build/android/fwprep |
      awk '$1 == "dep" { print $2, $3 }' |
      while read -r mod ver; do

        dir="$MODS/$(echo "$mod" | sed 's/[A-Z]/!&/g' | tr 'A-Z' 'a-z')@$ver"

        lic="$(ls "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/UNLICENSE* 2>/dev/null | head -1)"

        echo "== $mod $ver"

        if [ -n "$lic" ]; then
          cat "$lic"
        else
          echo "(no license file: https://pkg.go.dev/$mod@$ver)"
        fi

        echo
      done

  } > "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )

else
  echo "build-apk.sh: no Go: firmware preparation unavailable"
fi

# GPU host licenses.

if [ -f "$O/lib/arm64-v8a/libreims_vgpu.so" ]; then

  if [ ! -s build/gpu/host/LICENSES.txt ]; then
    echo "build-apk.sh: missing build/gpu/host/LICENSES.txt" >&2
    exit 1
  fi

  mkdir -p "$O/assets"

  cat build/gpu/host/LICENSES.txt >> "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )
fi

# Vulkan driver licenses.

if [ -f "$O/lib/arm64-v8a/libidroid_vulkan.so" ]; then

  if [ -f build/gpu/driver/LICENSES.txt ]; then

    mkdir -p "$O/assets"

    cat build/gpu/driver/LICENSES.txt >> "$O/assets/NOTICES.txt"

    (
      cd "$O"

      zip -q base.apk assets/NOTICES.txt
    )
  fi
fi

# App library licenses.

if [ -f app/libs/LICENSES.txt ]; then

  mkdir -p "$O/assets"

  cat app/libs/LICENSES.txt >> "$O/assets/NOTICES.txt"

  (
    cd "$O"

    zip -q base.apk assets/NOTICES.txt
  )
fi

# Camera firmware.

if [ -f build/camera/ISP.mediacapture ]; then

  mkdir -p "$O/assets/camera"

  cp build/camera/ISP.mediacapture "$O/assets/camera/"

  (
    cd "$O"

    zip -q base.apk assets/camera/ISP.mediacapture
  )

else
  echo "build-apk.sh: no build/camera/ISP.mediacapture: guest camera unavailable"
fi

# Audio driver.

if [ -f build/guest-audio/iDroidAudio.driver/iDroidAudio ]; then

  mkdir -p "$O/assets/audio"

  cp -R build/guest-audio/iDroidAudio.driver "$O/assets/audio/"

  (
    cd "$O"

    zip -q -r base.apk assets/audio
  )

else
  echo "build-apk.sh: no build/guest-audio: iOS will have no sound device"
fi

# Gamepad plugin.

if [ -f build/guest-gamepad/GamepadOutput.plugin/GamepadOutput ]; then

  mkdir -p "$O/assets/gamepad"

  cp -R build/guest-gamepad/GamepadOutput.plugin "$O/assets/gamepad/"

  (
    cd "$O"

    zip -q -r base.apk assets/gamepad
  )
fi

# macOS audio driver.

if [ -f build/guest-audio-mac/iDroidAudio.driver/Contents/MacOS/iDroidAudio ]; then

  mkdir -p "$O/assets/audio-mac"

  cp -R build/guest-audio-mac/iDroidAudio.driver "$O/assets/audio-mac/"

  (
    cd "$O"

    zip -q -r base.apk assets/audio-mac
  )

else
  echo "build-apk.sh: no build/guest-audio-mac: macOS will have no sound device"
fi

# Guest daemons.

mkdir -p "$O/assets/daemons"

for daemon in \
  build/guest-installer/idroid-installd \
  build/guest-installer/idroid-pkgclient \
  build/guest-installer/idroid-map-snapshot.dylib \
  build/guest-installer/idroid-sensors.dylib \
  build/guest-dns/idroid-dns \
  build/guest-location/idroid-location; do

  if [ -f "$daemon" ]; then
    cp "$daemon" "$O/assets/daemons/"
  else
    echo "build-apk.sh: no $daemon"
  fi

done

(
  cd "$O"

  zip -q -r base.apk assets/daemons
)

# macOS daemons.

mkdir -p "$O/assets/daemons-mac"

if [ -f build/guest-dns/idroid-dns-mac ]; then
  cp build/guest-dns/idroid-dns-mac "$O/assets/daemons-mac/idroid-dns"
else
  echo "build-apk.sh: no build/guest-dns/idroid-dns-mac"
fi

if [ -f build/guest-installer/idroid-mac-input ]; then
  cp build/guest-installer/idroid-mac-input "$O/assets/daemons-mac/"
else
  echo "build-apk.sh: no build/guest-installer/idroid-mac-input"
fi

(
  cd "$O"

  zip -q -r base.apk assets/daemons-mac
)

# Shared guest files.

if [ -d build/guest-installer/share ]; then

  mkdir -p "$O/assets/share"

  cp -R build/guest-installer/share/Payload "$O/assets/share/"

  (
    cd "$O"

    zip -q -r base.apk assets/share
  )
fi

# App license.

mkdir -p "$O/assets"

cp LICENSE "$O/assets/LICENSE"

(
  cd "$O"

  zip -q base.apk assets/LICENSE
)

# Align APK.

"$BT/zipalign" -f 4 "$O/base.apk" "$O/aligned.apk"

# Sign APK.

KS=build/debug.keystore

[ -f "$KS" ] || keytool -genkeypair \
  -keystore "$KS" \
  -storepass android \
  -keypass android \
  -alias debug \
  -keyalg RSA \
  -keysize 2048 \
  -validity 10000 \
  -dname "CN=iDroid debug" >/dev/null 2>&1

"$APKSIGNER" sign \
  --ks "$KS" \
  --ks-pass pass:android \
  --key-pass pass:android \
  --out "$O/idroid.apk" \
  "$O/aligned.apk"

ls -l "$O/idroid.apk"

echo "build-apk.sh: version $VERSION_NAME ($VERSION_CODE)"
