#!/bin/zsh
# Builds a Release .ipa for SideStore, AltStore or Feather, which sign it on
# install; it is signed ad hoc only to carry its entitlements. Releases are built by .github/workflows/release.yml.
#
#   scripts/build-ipa.sh            → build/Lily.ipa
set -euo pipefail
root=${0:A:h:h}
out=$root/build
derived=$out/DerivedData
app=$derived/Build/Products/Release-iphoneos/Lily.app

# The last build's app goes too, or files this one no longer has would stay in it
rm -rf "$out/Payload" "$out/Lily.ipa" "$app" "${app:h}/LilyWidget.appex"
# CI passes the Last.fm keys, a local build keeps its own file
if [[ -n ${CI:-} ]]; then
  if [[ -z ${LASTFM_API_KEY:-} || -z ${LASTFM_API_SECRET:-} ]]; then
    print "::error::The LASTFM_API_KEY and LASTFM_API_SECRET secrets are missing."
    exit 1
  fi
  # Never left on the runner for a later job to read
  trap 'rm -f "$root/Config/Secrets.xcconfig"' EXIT
  # A cancelled job's signal otherwise skips the trap above
  trap 'exit 1' INT TERM
  printf 'LASTFM_API_KEY = %s\nLASTFM_API_SECRET = %s\n' "$LASTFM_API_KEY" "$LASTFM_API_SECRET" > "$root/Config/Secrets.xcconfig"
fi
# Post-processing strips the symbol table, which otherwise names every source
# file and object file by its full path on the build machine.
xcodebuild -project "$root/Lily.xcodeproj" -scheme Lily -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath "$derived" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
  DEPLOYMENT_POSTPROCESSING=YES \
  build -quiet

mkdir -p "$out/Payload"
cp -R "$app" "$out/Payload/"
# SideStore takes the App Group from the signature's entitlements, so an unsigned build would lose it, the widget first
codesign --force --sign - --entitlements "$root/Config/Lily.entitlements" \
  "$out/Payload/Lily.app/PlugIns/LilyWidget.appex" "$out/Payload/Lily.app"
if grep -rqaF -e "$HOME" "$out/Payload"; then
  print -u2 "Lily.app still holds paths under $HOME; not packaging it."
  exit 1
fi
# ditto keeps the bundle's symlinks and permissions as an .ipa needs them.
(cd "$out" && ditto -c -k --norsrc --keepParent Payload Lily.ipa)
rm -rf "$out/Payload"

print "Built $out/Lily.ipa ($(du -h "$out/Lily.ipa" | cut -f1))"
