#!/bin/zsh
# Makes a Yuri release anyone can open: universal, Developer ID signed, notarized by Apple.
#
#   ./scripts/release.sh 0.2.0            builds build.noindex/release/Yuri.zip and Yuri.dmg
#   ./scripts/release.sh 0.2.0 --publish  then puts them on GitHub (people get the update)
#   ./scripts/release.sh 0.2.0 --draft    builds without Apple's notarization, to try it out
#
# Once, before the first release (it asks for an app-specific password from
# account.apple.com and keeps it in your keychain):
#   xcrun notarytool store-credentials yuri-notary --apple-id <you> --team-id <team>
#
# Yuri.zip is what the app's own updater downloads; Yuri.dmg is for new people. Keep the
# names: https://github.com/JeEonPark/Yuri/releases/latest/download/Yuri.dmg always works.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${1:-}
MODE=${2:-}
REPO=JeEonPark/Yuri
PROFILE=yuri-notary
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "Usage: release.sh 0.2.0 [--publish|--draft]" >&2; exit 1; }
[[ -z "$MODE" || "$MODE" == --publish || "$MODE" == --draft ]] || { echo "Unknown option $MODE" >&2; exit 1; }

if [[ "$MODE" != --draft ]]; then
  [[ -z "$(git status --porcelain)" ]] || { echo "Commit your changes first." >&2; exit 1; }
  xcrun notarytool history --keychain-profile $PROFILE >/dev/null 2>&1 || {
    echo "No notarization login yet. Run: xcrun notarytool store-credentials $PROFILE (see the top of this script)" >&2; exit 1; }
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
xcodebuild -project Yuri.xcodeproj -scheme Yuri -configuration Release -derivedDataPath build.noindex/rel \
  -destination "generic/platform=macOS" MARKETING_VERSION="$VERSION" OTHER_CODE_SIGN_FLAGS=--timestamp \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build | grep -E "error:|BUILD"

OUT=build.noindex/release
rm -rf $OUT && mkdir -p $OUT/dmg
APP=$OUT/dmg/Yuri.app
ditto build.noindex/rel/Build/Products/Release/Yuri.app $APP
codesign --verify --strict $APP
[[ "$(lipo -archs $APP/Contents/MacOS/Yuri)" == *x86_64*arm64* ]] || { echo "Not universal." >&2; exit 1; }

notarize() {
  [[ "$MODE" == --draft ]] && return
  echo "Apple is checking $1…"
  xcrun notarytool submit $1 --keychain-profile $PROFILE --wait | grep -E "^ *status: Accepted" >/dev/null || {
    echo "Apple didn't accept $1. See: xcrun notarytool history --keychain-profile $PROFILE" >&2; exit 1; }
}

# The app first, so its ticket travels inside both downloads.
ditto -c -k --keepParent $APP $OUT/Yuri.zip
notarize $OUT/Yuri.zip
if [[ "$MODE" != --draft ]]; then
  xcrun stapler staple -q $APP
  rm $OUT/Yuri.zip && ditto -c -k --keepParent $APP $OUT/Yuri.zip
fi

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
codesign --sign "Developer ID Application" --timestamp $OUT/Yuri.dmg
notarize $OUT/Yuri.dmg
[[ "$MODE" == --draft ]] || xcrun stapler staple -q $OUT/Yuri.dmg
echo "Ready: $OUT/Yuri.zip and $OUT/Yuri.dmg"

if [[ "$MODE" == --publish ]]; then
  git push origin HEAD:main
  gh release create "v$VERSION" $OUT/Yuri.zip $OUT/Yuri.dmg --repo $REPO --target "$(git rev-parse HEAD)" \
    --title "Yuri $VERSION" --generate-notes
fi
