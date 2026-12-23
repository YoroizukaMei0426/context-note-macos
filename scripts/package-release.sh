#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."

app="outputs/ContextNote.app"
codesign --verify --deep --strict "$app"
codesign --verify --strict "$app/Contents/Helpers/ContextNoteReminderAgent"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
archive="ContextNote-${version}-macOS.zip"
temporary="$(mktemp -d "$PWD/outputs/.ContextNote-release.XXXXXX")"
trap 'rm -f "$temporary/$archive" "$temporary/$archive.sha256"; rmdir "$temporary"' EXIT

ditto -c -k --norsrc --noextattr --noacl --keepParent "$app" "$temporary/$archive"
(cd "$temporary" && shasum -a 256 "$archive" > "$archive.sha256")
mv -f "$temporary/$archive" "$temporary/$archive.sha256" outputs/
echo "Packaged outputs/$archive"
