#!/usr/bin/env bash
# 배포용 빌드: Release 빌드 → Developer ID 서명 → 공증(notarize) → 스테이플 → DMG
#
# 필요한 것 (Apple Developer Program 계정):
#   - 키체인에 "Developer ID Application: 이름 (TEAMID)" 인증서
#   - 공증용 자격 증명 프로필 (한 번만):
#       xcrun notarytool store-credentials moxaterm-notary --apple-id <애플ID> --team-id <TEAMID>
#
# 사용법:
#   TEAM_ID=ABCDE12345 scripts/release.sh            # 서명 + 공증 + DMG
#   scripts/release.sh --unsigned                    # 서명 없이 로컬용 .app/.dmg 만
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/build/release"
NOTARY_PROFILE="${NOTARY_PROFILE:-moxaterm-notary}"
UNSIGNED=0
[[ "${1:-}" == "--unsigned" ]] && UNSIGNED=1

cd "$ROOT"
"$ROOT/scripts/build-libssh2.sh"
xcodegen generate -q

rm -rf "$OUT"
mkdir -p "$OUT"

if [[ $UNSIGNED -eq 1 ]]; then
  SIGN_ARGS=(CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual)
else
  : "${TEAM_ID:?TEAM_ID 환경 변수를 설정하세요 (예: TEAM_ID=ABCDE12345)}"
  SIGN_ARGS=(CODE_SIGN_IDENTITY="Developer ID Application" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$TEAM_ID"
             OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime")
fi

echo "==> Release 빌드"
xcodebuild -project MoxaTerm.xcodeproj -scheme MoxaTerm -configuration Release \
  -derivedDataPath "$OUT/dd" -destination 'generic/platform=macOS' \
  -skipPackagePluginValidation ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  "${SIGN_ARGS[@]}" build | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true

APP="$OUT/dd/Build/Products/Release/MoxaTerm.app"
[[ -d "$APP" ]] || { echo "빌드 실패"; exit 1; }
cp -R "$APP" "$OUT/"
APP="$OUT/MoxaTerm.app"

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$OUT/MoxaTerm-$VERSION.dmg"

if [[ $UNSIGNED -eq 0 ]]; then
  echo "==> 서명 확인"
  codesign --verify --deep --strict --verbose=2 "$APP"

  echo "==> 공증 (몇 분 걸릴 수 있음)"
  ditto -c -k --keepParent "$APP" "$OUT/MoxaTerm.zip"
  xcrun notarytool submit "$OUT/MoxaTerm.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose "$APP"
fi

echo "==> DMG"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "MoxaTerm $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"

if [[ $UNSIGNED -eq 0 ]]; then
  codesign --sign "Developer ID Application" --timestamp "$DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

echo "완료: $DMG"
