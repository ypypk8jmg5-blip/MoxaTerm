#!/usr/bin/env bash
# OpenSSL(정적) + libssh2(정적)를 arm64/x86_64 유니버설로 빌드해서
# Vendor/CLibSSH2.xcframework 하나로 묶는다. Swift에서는 `import CLibSSH2`.
#
# 사용법: scripts/build-libssh2.sh        (이미 있으면 건너뜀)
#         scripts/build-libssh2.sh --force
set -euo pipefail

OPENSSL_VERSION="3.5.10"   # LTS (2030-04까지 지원)
OPENSSL_SHA256="809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03"
LIBSSH2_VERSION="1.11.1"
LIBSSH2_SHA256="d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7"
MACOS_MIN="14.0"
ARCHS=(arm64 x86_64)

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/Vendor/.build"
OUT="$ROOT/Vendor/CLibSSH2.xcframework"
JOBS="$(sysctl -n hw.ncpu)"

if [[ -d "$OUT" && "${1:-}" != "--force" ]]; then
  echo "이미 있음: $OUT  (다시 빌드하려면 --force)"
  exit 0
fi

rm -rf "$WORK" "$OUT"
mkdir -p "$WORK/src" "$WORK/dist"

fetch() { # url sha256 dest
  curl -fsSL -o "$3" "$1"
  echo "$2  $3" | shasum -a 256 -c -
}

echo "==> 소스 내려받기"
fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" \
      "$OPENSSL_SHA256" "$WORK/src/openssl.tar.gz"
fetch "https://github.com/libssh2/libssh2/releases/download/libssh2-$LIBSSH2_VERSION/libssh2-$LIBSSH2_VERSION.tar.gz" \
      "$LIBSSH2_SHA256" "$WORK/src/libssh2.tar.gz"

# 라이브러리에 박히는 설정 경로 (이 Mac 의 폴더 대신). 관리자만 쓸 수 있는 위치라 남이 설정 파일을 끼워 넣을 수 없다.
NEUTRAL_PREFIX="/usr/local/moxaterm"

for ARCH in "${ARCHS[@]}"; do
  PREFIX="$WORK/dist/$ARCH"
  echo "==> OpenSSL $OPENSSL_VERSION ($ARCH)"
  rm -rf "$WORK/openssl-$ARCH" && mkdir -p "$WORK/openssl-$ARCH"
  tar -xzf "$WORK/src/openssl.tar.gz" -C "$WORK/openssl-$ARCH" --strip-components 1
  (
    cd "$WORK/openssl-$ARCH"
    # 라이브러리 안에 박히는 경로(OPENSSLDIR 등)가 빌드한 사람의 폴더가 되지 않도록
    # 중립적인 경로로 설정하고, 실제 설치는 DESTDIR 로 작업 폴더에 한다.
    ./Configure "darwin64-$ARCH-cc" no-shared no-tests no-docs no-apps no-module \
      --prefix="$NEUTRAL_PREFIX" --openssldir="$NEUTRAL_PREFIX/ssl" --libdir=lib \
      "-mmacosx-version-min=$MACOS_MIN" >/dev/null
    make -j"$JOBS" build_libs >/dev/null
    rm -rf "$WORK/stage-$ARCH"
    make install_dev DESTDIR="$WORK/stage-$ARCH" >/dev/null
  )
  rm -rf "$PREFIX" && mkdir -p "$(dirname "$PREFIX")"
  mv "$WORK/stage-$ARCH$NEUTRAL_PREFIX" "$PREFIX"
  rm -rf "$WORK/stage-$ARCH"

  echo "==> libssh2 $LIBSSH2_VERSION ($ARCH)"
  rm -rf "$WORK/libssh2-$ARCH" && mkdir -p "$WORK/libssh2-$ARCH"
  tar -xzf "$WORK/src/libssh2.tar.gz" -C "$WORK/libssh2-$ARCH" --strip-components 1
  cmake -S "$WORK/libssh2-$ARCH" -B "$WORK/libssh2-$ARCH/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS="-ffile-prefix-map=$WORK=/moxaterm-vendor" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_OSX_ARCHITECTURES="$ARCH" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
    -DCRYPTO_BACKEND=OpenSSL \
    -DOPENSSL_ROOT_DIR="$PREFIX" \
    -DOPENSSL_USE_STATIC_LIBS=TRUE \
    -DENABLE_ZLIB_COMPRESSION=ON \
    -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
    -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF -DLIBSSH2_BUILD_DOCS=OFF >/dev/null
  cmake --build "$WORK/libssh2-$ARCH/build" -j"$JOBS" >/dev/null
  cmake --install "$WORK/libssh2-$ARCH/build" >/dev/null

  # libssh2 + libssl + libcrypto 를 정적 라이브러리 하나로 합친다
  libtool -static -o "$PREFIX/libCLibSSH2.a" \
    "$PREFIX/lib/libssh2.a" "$PREFIX/lib/libssl.a" "$PREFIX/lib/libcrypto.a" 2>/dev/null
done

echo "==> 유니버설 라이브러리 + xcframework"
UNI="$WORK/dist/universal"
mkdir -p "$UNI/Headers"
lipo -create $(for A in "${ARCHS[@]}"; do echo "$WORK/dist/$A/libCLibSSH2.a"; done) -output "$UNI/libCLibSSH2.a"
cp "$WORK/dist/arm64/include/"libssh2*.h "$UNI/Headers/"
cat > "$UNI/Headers/module.modulemap" <<'EOF'
module CLibSSH2 {
    header "libssh2.h"
    header "libssh2_sftp.h"
    header "libssh2_publickey.h"
    link "z"
    export *
}
EOF
xcodebuild -create-xcframework -library "$UNI/libCLibSSH2.a" -headers "$UNI/Headers" -output "$OUT" >/dev/null

echo "완료: $OUT"
lipo -info "$UNI/libCLibSSH2.a"
