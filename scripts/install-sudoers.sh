#!/bin/zsh
# Install /etc/sudoers.d/pasteclone-deploy so ./scripts/build.sh can deploy
# PasteClone.app into /Applications without prompting for the login password.
#
# This is a one-time setup. Run it once with sudo. After that build.sh deploys silently.
#
# To revoke: sudo rm /etc/sudoers.d/pasteclone-deploy
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)/pasteclone-deploy.sudoers"
DST=/etc/sudoers.d/pasteclone-deploy

[[ -f "$SRC" ]] || { echo "❌ missing $SRC" >&2; exit 1; }

echo "==> validating sudoers syntax"
sudo visudo -cf "$SRC"

echo "==> installing to $DST (mode 0440, owner root:wheel)"
sudo install -m 0440 -o root -g wheel "$SRC" "$DST"

echo "==> re-validating installed file"
sudo visudo -cf "$DST"

echo
echo "✅ done. ./scripts/build.sh will now deploy to /Applications without prompting."
echo "   To revoke later:  sudo rm $DST"
