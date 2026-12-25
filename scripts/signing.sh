# Used by release.sh and install.sh: builds Yuri and has Apple sign it with the team's
# Developer ID. The certificate stays with Apple (cloud signing), so nothing is needed in the
# keychain, but Xcode must be signed in to an account of the team (Xcode → Settings → Accounts).

TEAM=$(sed -nE 's/^ *DEVELOPMENT_TEAM: ([A-Z0-9]+).*/\1/p' project.yml)

# archive_yuri <derived data folder> <archive> [build settings…]
# Signed only for this Mac here; the export signs it for real.
archive_yuri() {
  local derived=$1 archive=$2; shift 2
  rm -rf "$archive"
  xcodebuild -project Yuri.xcodeproj -scheme Yuri -configuration Release -derivedDataPath "$derived" \
    -destination "generic/platform=macOS" -archivePath "$archive" \
    CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO "$@" archive \
    | grep -E "error:|ARCHIVE"
}

# sign_yuri <archive> <folder> export|upload
# export: puts the signed Yuri.app in the folder. upload: sends it to Apple's notarization.
sign_yuri() {
  local archive=$1 folder=$2 destination=$3
  rm -rf "$folder" && mkdir -p "$folder"
  local options="$folder.plist"
  rm -f "$options"
  plutil -create xml1 "$options"
  plutil -insert method -string developer-id "$options"
  plutil -insert signingStyle -string automatic "$options"
  plutil -insert teamID -string "$TEAM" "$options"
  plutil -insert destination -string "$destination" "$options"
  xcodebuild -exportArchive -allowProvisioningUpdates -archivePath "$archive" -exportPath "$folder" \
    -exportOptionsPlist "$options" 2>&1 | grep -E "error:|EXPORT|Uploaded"
}
