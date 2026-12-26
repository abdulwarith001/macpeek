#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Locate Android SDK
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$SDK" ]; then
  if [ -d "$HOME/Library/Android/sdk" ]; then
    SDK="$HOME/Library/Android/sdk"
  elif [ -d "$HOME/Android/Sdk" ]; then
    SDK="$HOME/Android/Sdk"
  fi
fi

if [ -z "$SDK" ] || [ ! -d "$SDK" ]; then
  echo "ERROR: Android SDK not found. Set ANDROID_HOME or install it via Android Studio / sdkmanager." >&2
  exit 1
fi

# Auto-detect newest installed build-tools and platform jar (allows overrides via BUILD_TOOLS / PLATFORM_JAR)
if [ -z "${BUILD_TOOLS:-}" ]; then
  LATEST_BT="$(ls -1 "$SDK/build-tools" 2>/dev/null | sort -V | tail -n 1 || true)"
  if [ -z "$LATEST_BT" ]; then
    echo "ERROR: No Android build-tools found under $SDK/build-tools." >&2
    exit 1
  fi
  BUILD_TOOLS="$SDK/build-tools/$LATEST_BT"
fi

if [ -z "${PLATFORM_JAR:-}" ]; then
  LATEST_PLAT="$(ls -1 "$SDK/platforms" 2>/dev/null | grep -E '^android-[0-9]+$' | sort -V | tail -n 1 || true)"
  if [ -z "$LATEST_PLAT" ]; then
    echo "ERROR: No Android platforms found under $SDK/platforms." >&2
    exit 1
  fi
  PLATFORM_JAR="$SDK/platforms/$LATEST_PLAT/android.jar"
fi

echo "Using build-tools: $BUILD_TOOLS"
echo "Using platform:    $PLATFORM_JAR"

KEYSTORE="$SCRIPT_DIR/macpeektv-debug.keystore"
BUILD="$SCRIPT_DIR/build"

rm -rf "$BUILD"
mkdir -p "$BUILD/gen" "$BUILD/obj" "$BUILD/compiled_res" "$BUILD/dex"

# 1. Compile XML resources
"$BUILD_TOOLS/aapt2" compile --dir "$SCRIPT_DIR/res" -o "$BUILD/compiled_res/res.zip"

# 2. Link resources + manifest, generate R.java
"$BUILD_TOOLS/aapt2" link \
  -o "$BUILD/unsigned.apk" \
  -I "$PLATFORM_JAR" \
  --manifest "$SCRIPT_DIR/AndroidManifest.xml" \
  --java "$BUILD/gen" \
  "$BUILD/compiled_res/res.zip"

# 3. Compile Java sources
javac --release 11 \
  -cp "$PLATFORM_JAR" \
  -d "$BUILD/obj" \
  "$BUILD/gen/xyz/enigmare/macpeektv/R.java" \
  "$SCRIPT_DIR/src/xyz/enigmare/macpeektv/"*.java

# 4. Dex bytecode
"$BUILD_TOOLS/d8" \
  --min-api 26 \
  --lib "$PLATFORM_JAR" \
  --output "$BUILD/dex" \
  "$BUILD/obj/xyz/enigmare/macpeektv/"*.class

# 5. Add classes.dex to APK
(cd "$BUILD/dex" && zip -q "$BUILD/unsigned.apk" classes.dex)

# 6. Align APK
"$BUILD_TOOLS/zipalign" -f 4 "$BUILD/unsigned.apk" "$BUILD/aligned.apk"

# 7. Generate local signing key if missing
if [ ! -f "$KEYSTORE" ]; then
  keytool -genkeypair -v \
    -keystore "$KEYSTORE" \
    -alias macpeektv \
    -keyalg RSA -keysize 2048 -validity 3650 \
    -storepass android -keypass android \
    -dname "CN=MacPeekTV, O=Personal, C=US" >/dev/null 2>&1
fi

# 8. Sign APK
"$BUILD_TOOLS/apksigner" sign \
  --ks "$KEYSTORE" \
  --ks-pass pass:android \
  --key-pass pass:android \
  --ks-key-alias macpeektv \
  --out "$BUILD/MacPeekTV.apk" \
  "$BUILD/aligned.apk"

"$BUILD_TOOLS/apksigner" verify "$BUILD/MacPeekTV.apk"
ls -lh "$BUILD/MacPeekTV.apk"
echo "SUCCESS: $BUILD/MacPeekTV.apk"
