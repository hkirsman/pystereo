#!/usr/bin/env bash
# Build both standalone bundles on macOS:
#   dist/PyStereo/PyStereo.app   - Qt GUI + CLI batch tool
#   dist/PyStereoWeb/PyStereoWeb.app - Flask web UI (open http://127.0.0.1:8766)
#
# Creates .venv and installs deps if needed.
#
# Signing and notarisation (for release zips that open without a Gatekeeper
# warning): set PYSTEREO_CODESIGN_IDENTITY to your "Developer ID Application:
# ..." identity. The bundles are then signed with the hardened runtime,
# notarised by Apple and stapled. PYSTEREO_NOTARY_PROFILE names the notarytool
# keychain profile (default pystereo-notary). One-time setup: README.md,
# "Signed and notarised macOS builds".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 not found on PATH." >&2
  exit 1
fi

SIGN_IDENTITY="${PYSTEREO_CODESIGN_IDENTITY:-}"
NOTARY_PROFILE="${PYSTEREO_NOTARY_PROFILE:-pystereo-notary}"

if [[ -n "$SIGN_IDENTITY" ]]; then
  # Check before the long build, not after it.
  if [[ "$SIGN_IDENTITY" != "Developer ID Application:"* ]]; then
    echo "ERROR: PYSTEREO_CODESIGN_IDENTITY must be a 'Developer ID Application: ...'" >&2
    echo "  identity. Apple notarises nothing signed with an Apple Development one." >&2
    exit 1
  fi
  if ! security find-identity -v -p codesigning | grep -qF "\"$SIGN_IDENTITY\""; then
    echo "ERROR: '$SIGN_IDENTITY' is not in your keychain. Valid identities:" >&2
    security find-identity -v -p codesigning >&2
    exit 1
  fi
  if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "ERROR: notarytool keychain profile '$NOTARY_PROFILE' does not work." >&2
    echo "  Create it once with:" >&2
    echo "  xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <apple-id> --team-id <team-id>" >&2
    exit 1
  fi
  echo "Signing as: $SIGN_IDENTITY"
  export PYSTEREO_CODESIGN_IDENTITY="$SIGN_IDENTITY"
else
  echo "PYSTEREO_CODESIGN_IDENTITY not set - building unsigned (ad-hoc) bundles."
fi

# Upload one bundle to Apple's notary service, wait for the verdict, and
# staple the ticket so Gatekeeper accepts the app offline too.
notarize_app() {
  local app="$1"
  local label
  label="$(basename "$app")"
  local upload="$ROOT/dist/.notarize-${label%.app}.zip"

  codesign --verify --deep --strict --verbose=2 "$app"

  echo "Notarising $label (uploads it to Apple; usually a few minutes)..."
  rm -f "$upload"
  ditto -c -k --keepParent "$app" "$upload"
  local out
  out="$(xcrun notarytool submit "$upload" --keychain-profile "$NOTARY_PROFILE" \
    --wait --output-format json)" || true
  rm -f "$upload"

  local status id
  status="$(printf '%s' "$out" | "$ROOT/$PYTHON" -c \
    'import json, sys; print(json.load(sys.stdin).get("status", ""))' 2>/dev/null || true)"
  id="$(printf '%s' "$out" | "$ROOT/$PYTHON" -c \
    'import json, sys; print(json.load(sys.stdin).get("id", ""))' 2>/dev/null || true)"
  if [[ "$status" != "Accepted" ]]; then
    echo "ERROR: notarisation of $label ended with status '${status:-unknown}'." >&2
    echo "$out" >&2
    if [[ -n "$id" ]]; then
      echo "Notary log (lists each file Apple rejected):" >&2
      xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    fi
    exit 1
  fi

  xcrun stapler staple "$app"
  spctl --assess --type execute --verbose=2 "$app"
}

PYTHON=".venv/bin/python3"

if [[ ! -x "$ROOT/$PYTHON" ]]; then
  echo "Creating .venv..."
  python3 -m venv .venv
fi

echo "Installing project dependencies into .venv..."
"$ROOT/$PYTHON" -m pip install -U pip
"$ROOT/$PYTHON" -m pip install -r requirements.txt
"$ROOT/$PYTHON" -m pip install -q "PySide6-Essentials>=6.7.0"

echo "Initializing ml-sharp submodule (required for SHARP stereo methods)..."
git submodule update --init ml-sharp
if [[ ! -d "$ROOT/ml-sharp/src/sharp" ]]; then
  echo "ERROR: ml-sharp submodule is missing at $ROOT/ml-sharp/src/sharp" >&2
  echo "Run: git submodule update --init ml-sharp" >&2
  exit 1
fi
"$ROOT/$PYTHON" -m pip install -e ./ml-sharp --no-deps

echo "Installing optional Taichi (SHARP Taichi methods, faster GPU render)..."
"$ROOT/$PYTHON" -m pip install -q taichi 2>/dev/null || echo "  (taichi not installed - SHARP Taichi will use torch fallback)"

echo "Installing PyInstaller into .venv (if needed)..."
"$ROOT/$PYTHON" -m pip install -q -U pyinstaller

echo "Generating application icons..."
"$ROOT/$PYTHON" packaging/brand_icon.py

echo "Building PyStereo (batch GUI + CLI)..."
rm -rf dist/PyStereo dist/PyStereo.app
"$ROOT/$PYTHON" -m PyInstaller --noconfirm packaging/pystereo_batch.spec
rm -rf dist/PyStereo
mkdir -p dist/PyStereo
mv dist/PyStereo.app dist/PyStereo/

echo "Building PyStereoWeb (Flask server)..."
rm -rf dist/PyStereoWeb dist/PyStereoWeb.app
"$ROOT/$PYTHON" -m PyInstaller --noconfirm packaging/pystereo_web.spec
rm -rf dist/PyStereoWeb
mkdir -p dist/PyStereoWeb
mv dist/PyStereoWeb.app dist/PyStereoWeb/

if [[ -n "$SIGN_IDENTITY" ]]; then
  notarize_app "$ROOT/dist/PyStereo/PyStereo.app"
  notarize_app "$ROOT/dist/PyStereoWeb/PyStereoWeb.app"
fi

VERSION=$("$ROOT/$PYTHON" -c "from pystereo_core._version import __version__; print(__version__)")

echo "Packaging archives..."
(
  cd "$ROOT/dist"
  rm -f "PyStereo-${VERSION}-mac.zip" "PyStereoWeb-${VERSION}-mac.zip"
  # ditto keeps symlinks, extended attributes and the stapled ticket intact.
  ditto -c -k --keepParent PyStereo "PyStereo-${VERSION}-mac.zip"
  ditto -c -k --keepParent PyStereoWeb "PyStereoWeb-${VERSION}-mac.zip"
)

echo ""
echo "========================================================================"
echo "Build finished OK - version ${VERSION}."
echo ""
echo "Batch tool (GUI/CLI):"
echo "  $ROOT/dist/PyStereo/PyStereo.app"
echo "  Folder: $ROOT/dist/PyStereo/"
echo "  CLI: $ROOT/dist/PyStereo/PyStereo.app/Contents/MacOS/PyStereo --cli ..."
echo ""
echo "Web UI (Flask server - open http://127.0.0.1:8766 after starting):"
echo "  $ROOT/dist/PyStereoWeb/PyStereoWeb.app"
echo "  Folder: $ROOT/dist/PyStereoWeb/"
echo ""
echo "Archives (upload these to the GitHub release):"
echo "  $ROOT/dist/PyStereo-${VERSION}-mac.zip"
echo "  $ROOT/dist/PyStereoWeb-${VERSION}-mac.zip"
echo ""
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signed, notarised and stapled - the zips open on any Mac without a warning."
else
  echo "NOTE: these bundles are not signed or notarised, so other Macs block them."
  echo "  Set PYSTEREO_CODESIGN_IDENTITY for release builds (see README.md)."
  echo "  To open them the first time: right-click -> Open -> Open, or run:"
  echo "  xattr -dr com.apple.quarantine dist/PyStereo/ dist/PyStereoWeb/"
fi
echo "========================================================================"
