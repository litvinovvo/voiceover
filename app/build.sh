#!/bin/zsh
# Builds a self-contained Voiceover.app: Swift UI + embedded CPython + all Python packages.
#   app/build.sh             build into app/build/Voiceover.app
#   app/build.sh --install   also copy to ~/Applications
# Env: SIGN_IDENTITY: unset = self-signed identity from signing.sh (stable across builds), "-" = ad-hoc,
#      or "Developer ID Application: Name (TEAMID)" for a notarizable build (hardened runtime + timestamp).
# Needs uv on the build machine; package indexes come from your uv config (PyPI by default).
set -euo pipefail
setopt null_glob

HERE="${0:A:h}"
ROOT="${HERE:h}"
BUILD="$HERE/build"
APP="$BUILD/Voiceover.app"
RES="$APP/Contents/Resources"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
PYTHON_VERSION="3.12.16"
VERSION="$(sed -n 's/^VERSION = "\(.*\)"/\1/p' "$ROOT/voiceover/config.py")"
BUILD_ID="$(date -u +%Y%m%d%H%M%S)"

mkdir -p "$BUILD"

if [[ -f "$ROOT/uv.lock" ]]; then
  (cd "$ROOT" && uv export --format requirements-txt --no-emit-project --no-dev --frozen --no-header -o requirements.lock >/dev/null)
fi
LOCK_HASH="$(cat "$ROOT/requirements.lock" <(echo "$PYTHON_VERSION") | shasum -a 256 | cut -c1-16)"
RUNTIME="$BUILD/runtime-$LOCK_HASH"

if [[ ! -x "$RUNTIME/python/bin/python3.12" ]]; then
  echo "building Python runtime $PYTHON_VERSION ($LOCK_HASH)"
  rm -rf "$BUILD"/runtime-* "$BUILD/pyinstall"
  uv python install "$PYTHON_VERSION" --install-dir "$BUILD/pyinstall" --no-bin
  mkdir -p "$RUNTIME"
  cp -R "$BUILD"/pyinstall/cpython-"$PYTHON_VERSION"-macos-aarch64-none "$RUNTIME/python"
  rm -rf "$BUILD/pyinstall"
  PY="$RUNTIME/python/bin/python3.12"
  uv pip install --python "$PY" --break-system-packages --require-hashes --no-deps -r "$ROOT/requirements.lock"
  PYLIB="$RUNTIME/python/lib/python3.12"
  rm -rf "$PYLIB"/{test,idlelib,tkinter,turtledemo,ensurepip,lib2to3} "$PYLIB"/config-3.12-* \
    "$RUNTIME/python/include" "$RUNTIME/python/share" "$RUNTIME"/python/lib/{tcl,tk,itcl,thread}* \
    "$PYLIB"/lib-dynload/_tkinter*.so
  find "$RUNTIME/python" -name __pycache__ -type d -prune -exec rm -rf {} +
  find "$RUNTIME/python/bin" -mindepth 1 ! -name python3.12 ! -name python3 ! -name python -delete
  rm -rf "$RUNTIME/python/lib/pkgconfig"
  install_name_tool -id @rpath/libpython3.12.dylib "$RUNTIME/python/lib/libpython3.12.dylib"
  grep -rlIF "$BUILD/" "$RUNTIME/python" | while IFS= read -r f; do
    sed -i '' -e "s|$BUILD/pyinstall/cpython-$PYTHON_VERSION-macos-aarch64-none|/install|g" -e "s|$RUNTIME/python|/install|g" "$f"
  done
  PYTHONDONTWRITEBYTECODE=1 "$PY" -m compileall -f -q -j 0 --invalidation-mode unchecked-hash -s "$RUNTIME/python" -p python "$PYLIB" >/dev/null || true
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$RES" "$APP/Contents/Library/LaunchAgents"

swiftc -parse-as-library -O -swift-version 5 \
  -target arm64-apple-macos14.0 \
  -o "$APP/Contents/MacOS/Voiceover" \
  "$HERE"/Sources/*.swift

if [[ ! -f "$BUILD/AppIcon.icns" ]]; then
  swift "$HERE/make_icon.swift" "$BUILD/icon_1024.png"
  ICONSET="$BUILD/AppIcon.iconset"
  rm -rf "$ICONSET" && mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$BUILD/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$BUILD/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$BUILD/AppIcon.icns"
fi
cp "$BUILD/AppIcon.icns" "$RES/AppIcon.icns"

cp -R "$RUNTIME/python" "$RES/python"
SERVER_BIN="$RES/python/bin/Voiceover Server"
mv "$RES/python/bin/python3.12" "$SERVER_BIN"
for link in python3.12 python3 python; do ln -sf "Voiceover Server" "$RES/python/bin/$link"; done
SITE="$RES/python/lib/python3.12/site-packages"
rsync -a --exclude __pycache__ "$ROOT/voiceover" "$SITE/"
cp "$ROOT/voiceover/catalog.json" "$RES/catalog.json"
PYTHONDONTWRITEBYTECODE=1 "$SERVER_BIN" -m compileall -f -q --invalidation-mode unchecked-hash -s "$RES/python" -p python "$SITE/voiceover" >/dev/null

cat > "$APP/Contents/Library/LaunchAgents/local.voiceover.mcp.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>local.voiceover.mcp</string>
  <key>BundleProgram</key><string>Contents/Resources/python/bin/Voiceover Server</string>
  <key>ProgramArguments</key>
  <array><string>Voiceover Server</string><string>-s</string><string>-m</string><string>voiceover.server</string></array>
  <key>AssociatedBundleIdentifiers</key><array><string>local.voiceover.app</string></array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PYTHONDONTWRITEBYTECODE</key><string>1</string>
    <key>PYTHONNOUSERSITE</key><string>1</string>
    <key>HF_HUB_DISABLE_TELEMETRY</key><string>1</string>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Voiceover</string>
  <key>CFBundleDisplayName</key><string>Voiceover</string>
  <key>CFBundleIdentifier</key><string>local.voiceover.app</string>
  <key>CFBundleExecutable</key><string>Voiceover</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_ID</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSArchitecturePriority</key><array><string>arm64</string></array>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST

SIGN_ARGS=(--force)
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$("$HERE/signing.sh")"
  SIGN_ARGS+=(--keychain "${VOICEOVER_SIGNING_DIR:-$HOME/.config/voiceover-signing}/signing.keychain-db")
elif [[ "$SIGN_IDENTITY" == "Developer ID"* ]]; then
  SIGN_ARGS+=(--options runtime --timestamp)
fi
SIGN_ARGS+=(--sign "$SIGN_IDENTITY")
echo "signing ($SIGN_IDENTITY)"
find "$RES/python" -type f \( -name '*.so' -o -name '*.dylib' \) -print0 \
  | xargs -0 -n 64 -P 8 codesign "${SIGN_ARGS[@]}" 2> >(grep -v "replacing existing signature" >&2)
codesign "${SIGN_ARGS[@]}" --entitlements "$HERE/python.entitlements" "$SERVER_BIN" 2> >(grep -v "replacing existing signature" >&2)
codesign "${SIGN_ARGS[@]}" --identifier local.voiceover.app "$APP" 2> >(grep -v "replacing existing signature" >&2)
codesign --verify --deep --strict "$APP"
echo "built $APP ($(du -sh "$APP" | cut -f1))"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p "$INSTALL_DIR"
  rm -rf "$INSTALL_DIR/Voiceover.app"
  ditto "$APP" "$INSTALL_DIR/Voiceover.app"
  echo "installed $INSTALL_DIR/Voiceover.app"
fi
