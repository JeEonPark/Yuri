#!/bin/zsh
# Builds Yuri (Release, Developer ID signed) and installs it to /Applications.
# Quits a running Yuri first (asks politely, waits up to 5s, never force-kills).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/signing.sh

xcodegen generate >/dev/null
# Built under build.noindex: Spotlight skips ".noindex" folders, so build products never show
# up as extra copies of Yuri in the app list.
archive_yuri build.noindex build.noindex/Yuri.xcarchive
sign_yuri build.noindex/Yuri.xcarchive build.noindex/signed export

APP=build.noindex/signed/Yuri.app

# Passkeys (WebAuthn) need Apple's restricted browser entitlement, which only works with an
# approved Developer ID provisioning profile. Pass it as YURI_PASSKEY_PROFILE=/path/to/file.
# This signs again on this Mac, so it also needs the Developer ID certificate in the keychain.
if [[ -n "${YURI_PASSKEY_PROFILE:-}" ]]; then
  security cms -D -i "$YURI_PASSKEY_PROFILE" | grep -q "com.apple.developer.web-browser.public-key-credential" || {
    echo "That profile does not include the Web Browser Public Key Credential entitlement." >&2
    exit 1
  }
  cp "$YURI_PASSKEY_PROFILE" "$APP/Contents/embedded.provisionprofile"
  codesign --force --options runtime --timestamp \
    --entitlements Signing/Passkeys.entitlements \
    --sign "Developer ID Application" "$APP"
  echo "Signed with the passkey entitlement."
fi

codesign --verify --strict "$APP"

osascript -e 'with timeout of 5 seconds' -e 'quit app id "app.yuri.Yuri"' -e 'end timeout' 2>/dev/null || true
# The app itself, not Claude Code's bridge processes (`Yuri --mcp`), which keep running.
# By process name: a command line that merely mentions Yuri's path (the shell running this)
# isn't Yuri.
yuri_running() {
  local pid
  for pid in $(pgrep -x Yuri); do
    ps -o args= -p "$pid" | grep -qv -- "--mcp" && return 0
  done
  return 1
}
for i in {1..20}; do yuri_running || break; sleep 0.3; done
if yuri_running; then
  echo "Yuri is still running (a dialog may be open). Quit it and run this again." >&2
  exit 1
fi

rm -rf /Applications/Yuri.app
ditto "$APP" /Applications/Yuri.app
# A fresh modification date makes macOS drop its cached copy of the app icon.
touch /Applications/Yuri.app

# Only the installed copy may open web links: forget the build products, so macOS never
# sends a link (Yuri being the default browser) to a stale build.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# (N): a pattern that matches nothing is simply skipped instead of stopping the script.
for built in build.noindex/**/Yuri.app(N/); do
  [[ -d "$built" ]] && "$LSREGISTER" -u "$built" 2>/dev/null || true
done
"$LSREGISTER" -f /Applications/Yuri.app

open /Applications/Yuri.app
echo "Installed /Applications/Yuri.app"
