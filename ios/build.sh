#!/usr/bin/env bash
# phantom/ios/build.sh — cross-build the hook engine, then the dylib, then inject.
#
# Order matters: Dobby must exist as a static lib before Theos links the tweak,
# and the dylib must exist before it can be inserted into the app bundle.
#
#   ./build.sh deps     # one time: ios-cmake + Dobby
#   ./build.sh lib      # build Phantom.dylib
#   ./build.sh inject /path/to/decrypted.ipa
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

PANEL_URL="${PHANTOM_PANEL_URL:-http://127.0.0.1:8080}"

deps() {
  mkdir -p vendor tools
  if [ ! -d tools/ios-cmake ]; then
    git clone --depth 1 https://github.com/leetal/ios-cmake tools/ios-cmake
  fi
  if [ ! -d vendor/Dobby ]; then
    git clone --depth 1 https://github.com/jmpews/Dobby vendor/Dobby
  fi

  cmake -B vendor/Dobby/build-ios -S vendor/Dobby \
    -DCMAKE_TOOLCHAIN_FILE="$HERE/tools/ios-cmake/ios.toolchain.cmake" \
    -DPLATFORM=OS64 -DARCHS="arm64;arm64e" -DDEPLOYMENT_TARGET=15.0 \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_STATIC_LIB=ON \
    -DPlugin.SymbolResolver=ON \
    -DPlugin.Darwin.ObjectiveC=OFF \
    -DPlugin.Darwin.HideLibrary=OFF

  cmake --build vendor/Dobby/build-ios -j"$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"

  mkdir -p vendor/dobby/lib vendor/dobby/include
  find vendor/Dobby/build-ios -name 'libdobby*.a' -exec cp {} vendor/dobby/lib/libdobby.a \;
  cp vendor/Dobby/builtin-plugin/SymbolResolver/dobby.h vendor/dobby/include/ 2>/dev/null || \
    find vendor/Dobby -name 'dobby.h' -exec cp {} vendor/dobby/include/ \;
  [ -f vendor/dobby/lib/libdobby.a ] || {
    echo "libdobby.a not produced. check the cmake option names for your Dobby revision"; exit 1; }
  echo "deps ok -> vendor/dobby"
}

lib() {
  [ -f vendor/dobby/lib/libdobby.a ] || { echo "run: ./build.sh deps"; exit 1; }
  make clean >/dev/null 2>&1 || true
  make \
    Phantom_CFLAGS="-fobjc-arc -I. -Ivendor/dobby/include -DPHANTOM_PANEL_URL=@\"$PANEL_URL\" -DNDEBUG" \
    Phantom_LDFLAGS="-Lvendor/dobby/lib -ldobby"
  echo "built -> .theos/obj/Phantom.dylib"
}

inject() {
  IPA="${1:?usage: build.sh inject /path/to/decrypted.ipa}"
  DYLIB="$(find . -name 'Phantom.dylib' -path '*obj*' | head -1)"
  [ -f "$DYLIB" ] || { echo "build the dylib first"; exit 1; }
  WORK="$(mktemp -d)"
  unzip -q "$IPA" -d "$WORK"
  APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
  BIN="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"

  mkdir -p "$APP/Frameworks"
  cp "$DYLIB" "$APP/Frameworks/Phantom.dylib"
  # insert_dylib ships with ipapatch/ipapatch; optool works the same
  insert_dylib --strip-codesig --inplace \
      "@executable_path/Frameworks/Phantom.dylib" "$APP/$BIN" >/dev/null
  echo "injected. now re-sign with your own identity:"
  echo "  codesign -f -s \"Apple Development: you\" --entitlements ent.plist \"$APP/Frameworks/Phantom.dylib\""
  echo "  codesign -f -s \"Apple Development: you\" \"$APP\""
  echo "  rm -f signed.ipa && (cd \"$WORK\" && zip -qr - . ) > signed.ipa"
  echo "work dir: $WORK"
}

case "${1:-}" in
  deps) deps ;;
  lib) lib ;;
  inject) shift; inject "$@" ;;
  *) echo "usage: $0 {deps|lib|inject <ipa>}"; exit 1 ;;
esac
