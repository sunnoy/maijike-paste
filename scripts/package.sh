#!/bin/zsh
# Package PasteClone for transport to another Mac (no build required there).
#
# Output: ~/PasteClone-distribution.zip containing:
#   - PasteClone.app             (already signed with the self-signed cert)
#   - pc.crt                     (the public certificate)
#   - install-on-new-mac.sh      (the installer the receiver runs)
#
# The receiver double-clicks the zip, opens Terminal, and runs:
#   ./install-on-new-mac.sh
# That will trust the cert + drop the app into ~/Applications + clear quarantine
# + tell them to authorise Accessibility in System Settings.

set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="$HOME/Applications/PasteClone.app"
CERT_SRC="$HOME/.pasteclone-signing/pc.crt"
OUT_DIR=$(mktemp -d)
ZIP="$HOME/PasteClone-distribution.zip"

log() { echo "==> $*"; }

[[ -d "$APP_SRC" ]]   || { echo "❌ $APP_SRC missing — run ./scripts/build.sh first" >&2; exit 1; }
[[ -f "$CERT_SRC" ]]  || { echo "❌ $CERT_SRC missing — cert source folder is gone" >&2; exit 1; }

log "staging in $OUT_DIR"
cp -R "$APP_SRC" "$OUT_DIR/"
cp "$CERT_SRC" "$OUT_DIR/pc.crt"
# Bundle the uninstaller too so the recipient can cleanly remove later.
cp "$REPO/scripts/uninstall.sh" "$OUT_DIR/uninstall.sh"
chmod +x "$OUT_DIR/uninstall.sh"

# ---- write installer the receiver will run ----
cat > "$OUT_DIR/install-on-new-mac.sh" <<'INSTALLER'
#!/bin/zsh
# Installer for PasteClone on a fresh Mac.
# Run from the unzipped folder: ./install-on-new-mac.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HERE/PasteClone.app"
CERT="$HERE/pc.crt"

[[ -d "$APP" ]]  || { echo "❌ PasteClone.app missing next to this script" >&2; exit 1; }
[[ -f "$CERT" ]] || { echo "❌ pc.crt missing next to this script" >&2; exit 1; }

echo "==> trusting PasteClone Self Signed cert for codeSign"
security add-trusted-cert -d -r trustRoot -p codeSign -k login.keychain-db "$CERT" \
    || echo "(may need to enter your login password)"

echo "==> copying PasteClone.app to ~/Applications"
mkdir -p ~/Applications
rm -rf ~/Applications/PasteClone.app
cp -R "$APP" ~/Applications/

echo "==> clearing quarantine attribute (so Gatekeeper doesn't block first open)"
xattr -dr com.apple.quarantine ~/Applications/PasteClone.app 2>/dev/null || true

echo "==> launching"
open ~/Applications/PasteClone.app

cat <<'NOTE'

PasteClone installed.

⚠️  ONE-TIME SETUP REQUIRED:
   System Settings → Privacy & Security → Accessibility
   → click + → ⇧⌘G → paste:  ~/Applications
   → pick PasteClone.app → make sure its toggle is ON

   Without this, the ⌘V keystroke injection that powers "paste back to active
   app" will silently no-op.

To uninstall later, run  ./uninstall.sh  from this same folder.
NOTE
INSTALLER
chmod +x "$OUT_DIR/install-on-new-mac.sh"

log "compressing"
rm -f "$ZIP"
( cd "$OUT_DIR" && zip -r -q "$ZIP" . )

log "cleaning staging"
rm -rf "$OUT_DIR"

log "done"
echo
echo "📦  $ZIP"
echo "    size: $(du -h "$ZIP" | cut -f1)"
echo
echo "Send the zip to the other Mac. On that Mac:"
echo "  1. unzip"
echo "  2. cd into the unzipped folder"
echo "  3. ./install-on-new-mac.sh"
