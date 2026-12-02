#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Keep AppleDouble `._` members out of the zip. Info-ZIP extracts them as real
# files and codesign --verify --deep --strict then fails.
export COPYFILE_DISABLE=1

ICON="Resources/GDesk.icns"
NOTE="packaging/README.txt"
test -f "$ICON"
test -f "$NOTE"

# Whose name the signature would carry is settled before anything is built.
# A copy for distribution is signed under the company's name or not at all
# (scripts/signer.sh says why, and scripts/test-signer.sh tries the rule).
source scripts/signer.sh
IDENTITY="${GDESK_SIGN_IDENTITY:--}"
PROFILE="${GDESK_NOTARY_PROFILE:-}"
if [ "$IDENTITY" != "-" ]; then
  check_identity "$(security find-identity -v -p codesigning 2>/dev/null || true)" "$IDENTITY" || exit 1
elif [ -n "$PROFILE" ]; then
  echo "notarising needs GDESK_SIGN_IDENTITY: an ad hoc signature is not accepted" >&2
  exit 1
fi

swift build -c release --product GDesk

rm -rf build
mkdir -p build/GDesk.app/Contents/MacOS build/GDesk.app/Contents/Resources
cp .build/release/GDesk build/GDesk.app/Contents/MacOS/GDesk
chmod 755 build/GDesk.app/Contents/MacOS/GDesk
cp Info.plist build/GDesk.app/Contents/Info.plist
cp "$ICON" build/GDesk.app/Contents/Resources/GDesk.icns

BIN="build/GDesk.app/Contents/MacOS/GDesk"
chmod u+w "$BIN"

# The note that ships with the app says which Macs it runs on. Refuse to ship
# a binary that says otherwise. (`swift build -c release --arch arm64 --arch
# x86_64` does build for both; the Intel half has never been run, so it is not
# shipped.)
ARCHS=$(lipo -archs "$BIN")
if [ "$ARCHS" != "arm64" ] || ! grep -q "Apple silicon" "$NOTE"; then
  echo "binary is for '$ARCHS' but $NOTE promises Apple silicon only" >&2
  exit 1
fi

# Linked libraries are already system paths. Only then drop the toolchain rpath.
while IFS= read -r lib; do
  case "$lib" in
    /System/*|/usr/lib/*) ;;
    *)
      echo "non-system library: $lib" >&2
      exit 1
      ;;
  esac
done < <(otool -L "$BIN" | awk 'NR>1 {print $1}')

while IFS= read -r rpath; do
  [ -z "$rpath" ] && continue
  case "$rpath" in
    *Toolchains*|*.build*|*Xcode.app*|*grok_build_ui_app*)
      install_name_tool -delete_rpath "$rpath" "$BIN"
      ;;
  esac
done < <(otool -l "$BIN" | awk '/cmd LC_RPATH/{f=1} f && /path /{print $2; f=0}')

if otool -l "$BIN" | grep -E 'XcodeDefault.xctoolchain|\.build|Toolchains'; then
  echo "toolchain load command remains" >&2
  exit 1
fi

# Signed for the hardened runtime either way, so that what is tried here runs
# under the same rules as what is given out. With no identity named it is
# signed ad hoc: this Mac has no Developer ID. To sign for distribution:
#
#   GDESK_SIGN_IDENTITY="Developer ID Application: Mentat Research LLC (TEAMID)" scripts/build-app.sh
#
# (the certificate's name in full, or its hash from `security find-identity -v
# -p codesigning`; any other name is refused at the top of this script), and
# to have Apple notarise the result as well, name a notarytool keychain
# profile (made once with `xcrun notarytool store-credentials`):
#
#   GDESK_SIGN_IDENTITY="..." GDESK_NOTARY_PROFILE=gdesk scripts/build-app.sh
#
# The app needs no entitlements: it loads no code but the system's, and the
# `grok` it starts is a program of its own with its own signature.
xattr -cr build/GDesk.app
if [ "$IDENTITY" = "-" ]; then
  codesign --force --options runtime --sign - build/GDesk.app
else
  codesign --force --options runtime --timestamp --sign "$IDENTITY" build/GDesk.app
fi
codesign --verify --deep --strict build/GDesk.app
# Read whole before it is searched: a search that stops at its first match
# would end the pipe early, and that counts as a failure here.
SIGNED=$(codesign -d --verbose=2 build/GDesk.app 2>&1)
case "$SIGNED" in
  *flags=*runtime*) ;;
  *) echo "not signed for the hardened runtime" >&2; exit 1 ;;
esac
# And the name is read back from the signature itself. What was asked for
# was checked before the build; this is what the copy really carries. One
# that carries any other name is not left on disk.
if [ "$IDENTITY" != "-" ] && ! check_authority "$SIGNED"; then
  rm -rf build/GDesk.app build/GDesk-mac.zip
  exit 1
fi

if [ -n "$PROFILE" ]; then
  # Apple takes a zip of the app, and the ticket it gives back is stapled to
  # the app itself, so that it opens on a Mac that is offline.
  rm -f build/notarize.zip
  ditto --norsrc -c -k --keepParent build/GDesk.app build/notarize.zip
  xcrun notarytool submit build/notarize.zip --keychain-profile "$PROFILE" --wait
  rm -f build/notarize.zip
  xcrun stapler staple build/GDesk.app
  xcrun stapler validate build/GDesk.app
  spctl --assess --type execute --verbose=2 build/GDesk.app
  # The note that ships beside the app must not go on saying it is not notarised.
  NOTE="build/README.txt"
  sed '/^This build is not notarized/,$d' packaging/README.txt > "$NOTE"
fi

rm -rf build/archive-root
mkdir -p build/archive-root
ditto --norsrc build/GDesk.app build/archive-root/GDesk.app
ditto --norsrc "$NOTE" build/archive-root/README.txt
dot_clean -m build/archive-root
find build/archive-root -name '._*' -delete
find build/archive-root -name '.DS_Store' -delete
rm -f build/GDesk-mac.zip
ditto --norsrc -c -k build/archive-root build/GDesk-mac.zip
rm -rf build/archive-root
rm -f build/README.txt

# The upload path is Info-ZIP, not ditto -x. Refuse a zip that will not verify.
CHECK=$(mktemp -d)
unzip -q build/GDesk-mac.zip -d "$CHECK"
if find "$CHECK" -name '._*' -print -quit | grep -q .; then
  echo "zip contains AppleDouble files" >&2
  find "$CHECK" -name '._*' >&2
  exit 1
fi
codesign --verify --deep --strict "$CHECK/GDesk.app"
rm -rf "$CHECK"

echo "Built $PWD/build/GDesk.app"
echo "Archive $PWD/build/GDesk-mac.zip"
