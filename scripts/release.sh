#!/usr/bin/env bash
# 배포 패키지 만들기: Release 유니버설 빌드(Apple 실리콘 + Intel) → 서명 → DMG
#
# 두 가지 방식이 있다.
#
#   scripts/release.sh --internal
#       팀 내부 배포용. Apple 개발자 계정 없이 만든다 (ad-hoc 서명).
#       받는 사람은 처음 한 번 ‘그래도 열기’를 눌러야 한다 (DMG 안의 안내문 참고).
#
#   TEAM_ID=ABCDE12345 scripts/release.sh --notarize
#       정식 배포용. 경고 없이 바로 열린다. 필요한 것:
#         - Apple Developer Program 가입 (연 99달러)
#         - 키체인에 "Developer ID Application: 이름 (TEAMID)" 인증서
#         - 공증 자격 증명 (한 번만):
#             xcrun notarytool store-credentials moxaterm-notary --apple-id <애플ID> --team-id <TEAMID>
#
# 결과: dist/MoxaTerm-<버전>.dmg 와 .sha256
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# 이름이 .noindex 로 끝나는 폴더는 Spotlight 가 건너뛴다: 빌드한 사본이 앱 목록에 MoxaTerm 으로 또 나오지 않게
OUT="$ROOT/build.noindex/release"
DIST="$ROOT/dist"
NOTARY_PROFILE="${NOTARY_PROFILE:-moxaterm-notary}"

case "${1:-}" in
  --internal|--unsigned) MODE=internal ;;
  --notarize) MODE=notarize ;;
  *) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

cd "$ROOT"
"$ROOT/scripts/build-libssh2.sh"
xcodegen generate -q

rm -rf "$OUT"
mkdir -p "$OUT" "$DIST"

# 빌드 번호 = 커밋 수 (올릴수록 커진다)
BUILD_NUMBER=$(git rev-list --count HEAD 2>/dev/null || echo 1)

if [[ $MODE == internal ]]; then
  SIGN_ARGS=(CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="")
else
  : "${TEAM_ID:?TEAM_ID 환경 변수를 설정하세요 (예: TEAM_ID=ABCDE12345)}"
  security find-identity -v -p codesigning | grep -q "Developer ID Application" || {
    echo "키체인에 ‘Developer ID Application’ 인증서가 없습니다."; exit 1; }
  SIGN_ARGS=(CODE_SIGN_IDENTITY="Developer ID Application" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="$TEAM_ID"
             OTHER_CODE_SIGN_FLAGS="--timestamp --options=runtime")
fi

echo "==> Release 빌드 (arm64 + x86_64)"
xcodebuild -project MoxaTerm.xcodeproj -scheme MoxaTerm -configuration Release \
  -derivedDataPath "$OUT/dd" -destination 'generic/platform=macOS' \
  -skipPackagePluginValidation ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES STRIP_STYLE=non-global \
  DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
  OTHER_SWIFT_FLAGS='$(inherited) -file-prefix-map $(SRCROOT)=. -debug-prefix-map $(SRCROOT)=.' \
  "${SIGN_ARGS[@]}" build > "$OUT/build.log" 2>&1 || { grep -E "error:" "$OUT/build.log" | head -20; echo "빌드 실패: $OUT/build.log"; exit 1; }

APP="$OUT/dd/Build/Products/Release/MoxaTerm.app"
[[ -d "$APP" ]] || { echo "빌드 결과가 없습니다: $OUT/build.log"; exit 1; }
ditto "$APP" "$OUT/MoxaTerm.app"
APP="$OUT/MoxaTerm.app"

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG="$DIST/MoxaTerm-$VERSION.dmg"

echo "==> 점검"
echo "    버전 $VERSION (빌드 $BUILD_NUMBER), 아키텍처: $(lipo -archs "$APP/Contents/MacOS/MoxaTerm")"
codesign --verify --deep --strict "$APP"
# 빌드한 Mac 의 홈 폴더 경로(사용자 이름)가 배포본에 들어가지 않았는지
if LC_ALL=C grep -rqaF "$HOME/" "$APP"; then
  echo "배포본에 이 Mac 의 폴더 경로가 들어 있습니다:"; LC_ALL=C grep -rlaF "$HOME/" "$APP" | sed 's/^/    /'; exit 1
fi
echo "    빌드한 Mac 의 경로 없음"

if [[ $MODE == notarize ]]; then
  echo "==> 공증 (몇 분 걸릴 수 있음)"
  ditto -c -k --keepParent "$APP" "$OUT/MoxaTerm.zip"
  xcrun notarytool submit "$OUT/MoxaTerm.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute --verbose "$APP"
fi

# hdiutil 이 새 macOS 에서 내는 ‘deprecated’ 경고는 걸러낸다 (동작에는 문제없음)
hdiutil() { command hdiutil "$@" 2> >(grep -v "is deprecated" >&2); }

echo "==> DMG"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/MoxaTerm.app"
ln -s /Applications "$STAGE/응용 프로그램"
if [[ $MODE == internal ]]; then
  cp "$ROOT/scripts/dmg/설치 안내 (내부 배포).txt" "$STAGE/처음 열기 전에 읽어 주세요.txt"
else
  cp "$ROOT/scripts/dmg/설치 안내.txt" "$STAGE/처음 열기 전에 읽어 주세요.txt"
fi
# DMG 를 열었을 때 보이는 디스크 아이콘
cp "$APP/Contents/Resources/AppIcon.icns" "$STAGE/.VolumeIcon.icns"

rm -f "$DMG"
RW="$OUT/rw.dmg"
hdiutil create -volname "MoxaTerm $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDRW -ov "$RW" >/dev/null
MNT=$(hdiutil attach -readwrite -noverify -noautoopen "$RW" | awk -F'\t' '/\/Volumes\//{print $NF}')
SetFile -a C "$MNT" 2>/dev/null || xcrun SetFile -a C "$MNT" 2>/dev/null || true
hdiutil detach "$MNT" -quiet
hdiutil convert "$RW" -format UDZO -imagekey zlib-level=9 -o "$DMG" >/dev/null
rm -rf "$STAGE" "$RW"

# 빌드하면서 시스템에 등록된 사본을 등록에서 빼고 지운다: Finder 서비스와 ‘다음으로 열기’가 설치된 앱만 쓰도록
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for COPY in "$APP" "$OUT/dd/Build/Products/Release/MoxaTerm.app" "$MNT/MoxaTerm.app"; do
  "$LSREGISTER" -u "$COPY" >/dev/null 2>&1 || true
done
rm -rf "$APP" "$OUT/dd/Build/Products/Release/MoxaTerm.app"

if [[ $MODE == notarize ]]; then
  codesign --sign "Developer ID Application" --timestamp "$DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$DMG"
fi

hdiutil verify "$DMG" >/dev/null
(cd "$DIST" && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")

echo
echo "완료: $DMG ($(du -h "$DMG" | cut -f1))"
echo "SHA-256: $(cut -d' ' -f1 "$DMG.sha256")"
