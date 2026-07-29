#!/bin/zsh
# Build + sign + deploy PasteClone.
#
# Uses a local self-signed code signing cert so TCC (Accessibility, Input
# Monitoring, …) recognises the binary across rebuilds — the designated
# requirement embeds the cert's leaf SHA1, which is stable.
#
# Usage:
#   ./scripts/build.sh             # build + sign + deploy + relaunch
#   ./scripts/build.sh --release   # build the installable Release product
#   ./scripts/build.sh --no-deploy # build + sign only (don't kill running app)
#   ./scripts/build.sh --no-launch # build + sign + deploy, but don't open it
#   ./scripts/build.sh --clean     # purge DerivedData then full build
#
# Cert source lives in ~/.pasteclone-signing/ (survives /tmp wipe). If keychain
# entry is missing the script regenerates it from there; if both are missing it
# creates a fresh self-signed cert (10 yr). You'll then need to re-authorise
# Accessibility once, because the cert leaf hash changed.

set -euo pipefail

# ---- options ----
DEPLOY=1
LAUNCH=1
CLEAN=0
CONFIGURATION=Debug
for arg in "$@"; do
    case "$arg" in
        --release)    CONFIGURATION=Release ;;
        --no-deploy)  DEPLOY=0; LAUNCH=0 ;;
        --no-launch)  LAUNCH=0 ;;
        --clean)      CLEAN=1 ;;
        --help|-h)    sed -n '3,18p' "$0"; exit 0 ;;
        *)            echo "unknown arg: $arg" >&2; exit 2 ;;
    esac
done

REPO="$(cd "$(dirname "$0")/.." && pwd)"
CERT_NAME="PasteClone Self Signed"
CERT_DIR=$HOME/.pasteclone-signing
CERT_CRT="$CERT_DIR/pc.crt"
CERT_KEY="$CERT_DIR/pc.key"
ENT="$REPO/PasteClone/Resources/PasteClone.local.entitlements"
DEST=/Applications/PasteClone.app
# DerivedData 路径会带 Xcode 生成的 hash 后缀，xcodebuild 自己知道，不要硬写

die() { echo "❌ $*" >&2; exit 1; }
log() { echo "==> $*"; }

# ---- ensure cert in keychain ----
if ! security find-identity -v -p codesigning login.keychain-db 2>/dev/null | grep -qF "$CERT_NAME"; then
    log "no codesigning identity '$CERT_NAME' in keychain"
    mkdir -p "$CERT_DIR"
    if [[ ! -f "$CERT_KEY" ]]; then
        log "generating new RSA key"
        openssl genrsa -out "$CERT_KEY" 2048 2>/dev/null
    fi
    if [[ ! -f "$CERT_CRT" ]]; then
        log "generating new self-signed cert (10y)"
        openssl req -new -x509 -days 3650 -key "$CERT_KEY" -out "$CERT_CRT" \
            -subj "/CN=$CERT_NAME" 2>/dev/null
    fi
    log "importing cert into login keychain (may prompt for keychain password)"
    security import "$CERT_CRT" -k login.keychain-db -A 2>/dev/null
    log "trusting cert for codeSign (may prompt for login password)"
    security add-trusted-cert -d -r trustRoot -p codeSign -k login.keychain-db "$CERT_CRT" 2>/dev/null
    log "⚠️  cert just installed — Accessibility/Input-Monitoring permission must be re-granted once"
fi

# ---- entitlements file sanity check ----
[[ -f "$ENT" ]] || die "missing entitlements file: $ENT"

cd "$REPO"

# ---- optional clean ----
if [[ "$CLEAN" -eq 1 ]]; then
    log "removing DerivedData for this project"
    # 让 xcodebuild 自己 clean，不去手撕 DerivedData 目录（避免猜后缀）
    xcodebuild -project PasteClone.xcodeproj -scheme PasteClone clean 2>&1 | tail -3
fi

# ---- build ----
log "xcodebuild $CONFIGURATION"
# Use pipefail so xcodebuild failure aborts the script even when piped to grep.
set -o pipefail
if ! xcodebuild -project PasteClone.xcodeproj -scheme PasteClone -configuration "$CONFIGURATION" build \
        2>&1 | tee /tmp/pasteclone-build.log | grep -E "error:|warning: .*error|BUILD " | tail -20; then
    die "xcodebuild failed — see /tmp/pasteclone-build.log"
fi
# Verify BUILD SUCCEEDED really appeared (grep can hide a fail in some Xcode versions)
grep -q "BUILD SUCCEEDED" /tmp/pasteclone-build.log || die "BUILD did not succeed — see /tmp/pasteclone-build.log"

BUILT=$(xcodebuild -project PasteClone.xcodeproj -scheme PasteClone -configuration "$CONFIGURATION" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/BUILT_PRODUCTS_DIR/{print $2; exit}')
APP="$BUILT/PasteClone.app"
[[ -d "$APP" ]] || die "built app not found at: $APP"
log "built: $APP"

# ---- codesign ----
log "codesign with $CERT_NAME"
codesign --remove-signature "$APP" 2>/dev/null || true
codesign --force --deep --sign "$CERT_NAME" --entitlements "$ENT" "$APP"
codesign --verify --verbose=2 "$APP" 2>&1 | tail -3

# ---- deploy ----
if [[ "$DEPLOY" -eq 0 ]]; then
    log "skipping deploy (--no-deploy)"
    log "designated requirement:"
    codesign -d --requirements - "$APP" 2>&1 | tail -1
    exit 0
fi

log "deploying to $DEST (sudo required for /Applications)"
pkill -f "PasteClone.app/Contents/MacOS/PasteClone" 2>/dev/null || true
# Wait for process to actually exit so rm -rf doesn't race
for _ in 1 2 3 4 5; do
    pgrep -qf "PasteClone.app/Contents/MacOS/PasteClone" || break
    sleep 0.3
done
sudo rm -rf "$DEST"
sudo cp -R "$APP" "$DEST"
sudo xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

log "designated requirement:"
codesign -d --requirements - "$DEST" 2>&1 | tail -1

# ---- launch ----
if [[ "$LAUNCH" -eq 0 ]]; then
    log "skipping launch (--no-launch)"
    exit 0
fi

log "launching"
open "$DEST"
# Wait up to 4 s for the process to appear, then report
PID=""
for _ in 1 2 3 4 5 6 7 8; do
    PID=$(pgrep -f "PasteClone.app/Contents/MacOS/PasteClone" || true)
    [[ -n "$PID" ]] && break
    sleep 0.5
done
if [[ -z "$PID" ]]; then
    die "app failed to launch — check Console for crash log"
fi
log "PID=$PID"
