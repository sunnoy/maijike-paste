#!/bin/zsh
# Uninstall PasteClone from this Mac.
#
# Removes:
#   - ~/Applications/PasteClone.app
#   - the self-signed "PasteClone Self Signed" cert trust + keychain entry
#   - ~/.pasteclone-signing/  (cert source, optional — kept by default)
#   - the SwiftData store (~/Library/Application Support/PasteClone/)
#   - the FTS search index sqlite
#   - all UserDefaults under com.research.pasteclone
#
# Does NOT touch:
#   - System Settings → Accessibility (no API to remove a TCC entry; you must
#     untick the PasteClone row manually)
#
# Usage:
#   ./scripts/uninstall.sh              # interactive, asks before destructive ops
#   ./scripts/uninstall.sh --yes        # no prompts, kill everything
#   ./scripts/uninstall.sh --keep-cert  # don't touch keychain / ~/.pasteclone-signing

set -euo pipefail

YES=0
KEEP_CERT=0
for arg in "$@"; do
    case "$arg" in
        --yes|-y)     YES=1 ;;
        --keep-cert)  KEEP_CERT=1 ;;
        --help|-h)    sed -n '2,18p' "$0"; exit 0 ;;
        *)            echo "unknown arg: $arg" >&2; exit 2 ;;
    esac
done

CERT_NAME="PasteClone Self Signed"
CERT_DIR=$HOME/.pasteclone-signing
APP=~/Applications/PasteClone.app
DEFAULTS_DOMAIN=com.research.pasteclone
STORE=~/Library/Application\ Support/PasteClone

log() { echo "==> $*"; }
ask() {
    [[ "$YES" -eq 1 ]] && return 0
    printf "%s [y/N]: " "$1"
    read -r ans
    [[ "$ans" == "y" || "$ans" == "Y" ]]
}

# 1. Kill running process
if pgrep -qf "PasteClone.app/Contents/MacOS/PasteClone"; then
    log "killing running PasteClone"
    pkill -f "PasteClone.app/Contents/MacOS/PasteClone" 2>/dev/null || true
    sleep 1
fi

# 2. Remove the app bundle
if [[ -d "$APP" ]]; then
    if ask "remove $APP?"; then
        rm -rf "$APP"
        log "removed app"
    fi
else
    log "no app at $APP — skipping"
fi

# 3. Remove local data
if [[ -d "$STORE" ]]; then
    if ask "remove SwiftData store + FTS index ($STORE)?"; then
        rm -rf "$STORE"
        log "removed local data"
    fi
fi

# 4. Wipe UserDefaults
if ask "wipe all UserDefaults under $DEFAULTS_DOMAIN?"; then
    defaults delete "$DEFAULTS_DOMAIN" 2>/dev/null && log "wiped defaults" \
        || log "no defaults to wipe (already clean)"
fi

# 5. Cert cleanup (optional)
if [[ "$KEEP_CERT" -eq 0 ]]; then
    if security find-identity -v -p codesigning login.keychain-db 2>/dev/null | grep -qF "$CERT_NAME"; then
        if ask "remove '$CERT_NAME' cert from keychain + trust?"; then
            # Find the cert hash and delete both cert + private key
            HASH=$(security find-certificate -c "$CERT_NAME" -Z 2>/dev/null | awk '/SHA-1 hash:/{print $NF; exit}')
            if [[ -n "$HASH" ]]; then
                security delete-certificate -Z "$HASH" 2>/dev/null || true
                log "removed cert from keychain (hash $HASH)"
            fi
            # Trust settings auto-removed when cert deleted
        fi
    fi
    if [[ -d "$CERT_DIR" ]]; then
        if ask "remove cert source folder $CERT_DIR?"; then
            rm -rf "$CERT_DIR"
            log "removed cert source"
        fi
    fi
fi

cat <<'NOTE'

PasteClone uninstalled.

⚠️  ONE THING YOU STILL NEED TO DO MANUALLY:
   System Settings → Privacy & Security → Accessibility
   → find "PasteClone" row → uncheck it / click − to remove

   macOS gives no API to delete TCC entries; only you can do it.
NOTE
