#!/bin/zsh
# Makes a Yuri release anyone can open: universal, Developer ID signed, notarized by Apple.
#
#   ./scripts/release.sh 0.2.0            builds build.noindex/release/Yuri.zip and Yuri.dmg
#   ./scripts/release.sh 0.2.0 --publish  then puts them on GitHub (people get the update)
#   ./scripts/release.sh 0.2.0 --draft    builds without Apple's notarization, to try it out
#
# Xcode signs and notarizes with the account it's signed in to (see signing.sh): no certificate
# or password to set up. Yuri.dmg itself isn't signed, only the app inside: Apple keeps the
# certificate, and Xcode doesn't sign disk images.
#
# Yuri.zip is what the app's own updater downloads; Yuri.dmg is for new people. Keep the
# names: https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg always works.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/signing.sh

VERSION=${1:-}
MODE=${2:-}
REPO=JeEonPark/Yuri
NOTARY_MINUTES=60  # how long to wait for Apple
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "Usage: release.sh 0.2.0 [--publish|--draft]" >&2; exit 1; }
[[ -z "$MODE" || "$MODE" == --publish || "$MODE" == --draft ]] || { echo "Unknown option $MODE" >&2; exit 1; }

if [[ "$MODE" != --draft ]]; then
  [[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first." >&2; exit 1; }
fi
if [[ "$MODE" == --publish ]]; then
  # Everything in this history goes public: only GitHub's noreply addresses.
  if git log --format='%ae%n%ce' | grep -qv 'users.noreply.github.com$'; then
    echo "This branch has commits with a private email address. Publish from the public branch." >&2; exit 1
  fi
  # The repository's owner, whichever account gh is using now.
  export GH_TOKEN=$(gh auth token --user "${REPO%%/*}")
  [[ "$(git remote get-url origin 2>/dev/null)" == *"$REPO"* ]] || { echo "origin isn't $REPO." >&2; exit 1; }
fi

if [[ "$MODE" != --draft ]] && ! grep -q "MARKETING_VERSION: \"$VERSION\"" project.yml; then
  BUILD=$(sed -nE 's/.*CURRENT_PROJECT_VERSION: "([0-9]+)"/\1/p' project.yml)
  sed -i '' -E "s/(MARKETING_VERSION: )\".*\"/\1\"$VERSION\"/; s/(CURRENT_PROJECT_VERSION: )\".*\"/\1\"$((BUILD + 1))\"/" project.yml
  xcodegen generate >/dev/null  # also writes Info.plist
  git add project.yml Yuri/Info.plist
  # Dated by the day only.
  DAY="$(date -u +%Y-%m-%d)T00:00:00+0000"
  GIT_AUTHOR_DATE=$DAY GIT_COMMITTER_DATE=$DAY git commit -qm "Yuri $VERSION"
fi

xcodegen generate >/dev/null
echo "Building Yuri $VERSION…"
OUT=build.noindex/release
ARCHIVE=build.noindex/rel/Yuri.xcarchive
rm -rf $OUT && mkdir -p $OUT/dmg
APP=$OUT/dmg/Yuri.app
archive_yuri build.noindex/rel $ARCHIVE MARKETING_VERSION="$VERSION"

# Leaves the notarized app, its ticket attached, in the folder. While Apple is still checking,
# the export fails ("is processing"), so it's tried again until the time is up. Any other
# failure gets a few tries (the network), then stops.
notarized() {
  local folder=$1 log=build.noindex/rel/notarized.log deadline=$((SECONDS + NOTARY_MINUTES * 60)) failures=0
  echo "Apple is checking Yuri (up to $NOTARY_MINUTES minutes)…"
  while true; do
    rm -rf "$folder"
    xcodebuild -exportNotarizedApp -archivePath $ARCHIVE -exportPath "$folder" >$log 2>&1 && [[ -d "$folder/Yuri.app" ]] && return
    if grep -q "is processing" $log; then failures=0; else failures=$((failures + 1)); fi
    if (( failures >= 5 || SECONDS >= deadline )); then
      echo "Apple hasn't approved Yuri. Its last answer:" >&2; tail -5 $log >&2; exit 1
    fi
    sleep 20
  done
}

if [[ "$MODE" == --draft ]]; then
  sign_yuri $ARCHIVE build.noindex/rel/signed export
else
  sign_yuri $ARCHIVE build.noindex/rel/signed upload
  notarized build.noindex/rel/signed
fi
ditto build.noindex/rel/signed/Yuri.app $APP

# The app's ticket travels inside both downloads.
ditto -c -k --keepParent $APP $OUT/Yuri.zip
ln -s /Applications $OUT/dmg/Applications
# How its window looks: a picture and a Finder layout, copied as they are (see scripts/dmg).
mkdir $OUT/dmg/.background
cp scripts/dmg/background.tiff $OUT/dmg/.background/
cp scripts/dmg/DS_Store $OUT/dmg/.DS_Store
cp $APP/Contents/Resources/AppIcon.icns $OUT/dmg/.VolumeIcon.icns
# The volume only shows its icon with a flag that has to be set on the volume itself.
hdiutil create -quiet -volname Yuri -srcfolder $OUT/dmg -format UDRW $OUT/rw.dmg
hdiutil attach -quiet -nobrowse -mountpoint $OUT/volume $OUT/rw.dmg
xcrun SetFile -a C $OUT/volume
hdiutil detach -quiet $OUT/volume || { sleep 2; hdiutil detach -quiet -force $OUT/volume; }
hdiutil convert -quiet $OUT/rw.dmg -format UDZO -o $OUT/Yuri.dmg
rm $OUT/rw.dmg

# The app as people will get it: whole, universal, signed by the team, and opened by macOS.
check() {
  local app=$1
  codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\"" "$app"
  [[ "$(lipo -archs "$app/Contents/MacOS/Yuri")" == *x86_64*arm64* ]] || { echo "Not universal." >&2; return 1; }
  [[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" == "$VERSION" ]] || { echo "Not version $VERSION." >&2; return 1; }
  [[ "$MODE" == --draft ]] && return
  xcrun stapler validate "$app"
  spctl -a -vv -t exec "$app"
}
CHECK=$(mktemp -d)
trap 'hdiutil detach -quiet $CHECK/dmg 2>/dev/null || true; rm -rf $CHECK/zip; rmdir $CHECK/dmg $CHECK 2>/dev/null || true' EXIT
mkdir $CHECK/zip $CHECK/dmg
ditto -x -k $OUT/Yuri.zip $CHECK/zip
hdiutil attach -quiet -nobrowse -readonly -mountpoint $CHECK/dmg $OUT/Yuri.dmg
echo "Checking Yuri.zip…"; check $CHECK/zip/Yuri.app
echo "Checking Yuri.dmg…"; check $CHECK/dmg/Yuri.app
[[ "$MODE" != --draft ]] || echo "Not notarized (--draft): other Macs won't open it."
echo "Ready: $OUT/Yuri.zip and $OUT/Yuri.dmg"

if [[ "$MODE" == --publish ]]; then
  git push origin HEAD:main
  gh release create "v$VERSION" $OUT/Yuri.zip $OUT/Yuri.dmg --repo $REPO --target "$(git rev-parse HEAD)" \
    --title "Yuri $VERSION" --generate-notes
fi
