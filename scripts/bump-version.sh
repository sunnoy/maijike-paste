#!/bin/zsh
# Increment PasteClone's visible patch version and internal build number.
# Invoked once by the shared scheme before every build action.

set -euo pipefail

REPO="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
INFO="$REPO/PasteClone/Resources/Info.plist"
SPEC="$REPO/project.yml"
PLIST_BUDDY=/usr/libexec/PlistBuddy

[[ -f "$INFO" ]] || { echo "error: missing $INFO" >&2; exit 1; }

VERSION=$("$PLIST_BUDDY" -c "Print :CFBundleShortVersionString" "$INFO")
BUILD=$("$PLIST_BUDDY" -c "Print :CFBundleVersion" "$INFO")

IFS=. read -r MAJOR MINOR PATCH <<< "$VERSION"
[[ "$MAJOR" == <-> && "$MINOR" == <-> && "$PATCH" == <-> ]] \
    || { echo "error: invalid version: $VERSION" >&2; exit 1; }
[[ "$BUILD" == <-> ]] || { echo "error: invalid build number: $BUILD" >&2; exit 1; }

NEW_VERSION="$MAJOR.$MINOR.$((PATCH + 1))"
NEW_BUILD="$((BUILD + 1))"

"$PLIST_BUDDY" -c "Set :CFBundleShortVersionString $NEW_VERSION" "$INFO"
"$PLIST_BUDDY" -c "Set :CFBundleVersion $NEW_BUILD" "$INFO"

# Keep the XcodeGen source of truth aligned so regenerating the project does
# not reset versions. The current build reads Info.plist directly.
python3 - "$SPEC" "$NEW_VERSION" "$NEW_BUILD" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
version = sys.argv[2]
build = sys.argv[3]
text = path.read_text()
text, short_count = re.subn(
    r'(\s+CFBundleShortVersionString:\s*)"[^"]+"',
    rf'\g<1>"{version}"',
    text,
    count=1,
)
text, bundle_count = re.subn(
    r'(\s+CFBundleVersion:\s*)"[^"]+"',
    rf'\g<1>"{build}"',
    text,
    count=1,
)
text, marketing_count = re.subn(
    r'(\s+MARKETING_VERSION:\s*)"[^"]+"',
    rf'\g<1>"{version}"',
    text,
    count=1,
)
text, project_count = re.subn(
    r'(\s+CURRENT_PROJECT_VERSION:\s*)"[^"]+"',
    rf'\g<1>"{build}"',
    text,
    count=1,
)
if (short_count, bundle_count, marketing_count, project_count) != (1, 1, 1, 1):
    raise SystemExit("error: project.yml version fields are missing or duplicated")
path.write_text(text)
PY

echo "PasteClone version: $VERSION ($BUILD) -> $NEW_VERSION ($NEW_BUILD)"
