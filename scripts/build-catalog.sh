#!/usr/bin/env bash
# docs/catalog/catalog.html → docs/MoxaTerm-카탈로그.pdf (Google Chrome 필요, 글꼴을 받으려면 인터넷 연결 필요)
# 사용법: scripts/build-catalog.sh [결과 PDF 경로]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/docs/MoxaTerm-카탈로그.pdf}"
CHROME="${CHROME:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP" 2>/dev/null || true' EXIT

# Chrome 이 가끔 실패하므로 다시 시도하고, 글꼴이 들어간 PDF 만 결과로 쓴다
for TRY in 1 2 3 4; do
  # 쓰던 Chrome 과 섞이지 않게 임시 프로필로 연다
  "$CHROME" --headless=new --user-data-dir="$TMP/profile$TRY" --no-first-run --disable-gpu --no-pdf-header-footer \
    --virtual-time-budget=15000 --print-to-pdf="$TMP/out.pdf" "file://$ROOT/docs/catalog/catalog.html" 2>/dev/null || continue
  if LC_ALL=C grep -aq NotoSansKR "$TMP/out.pdf" && LC_ALL=C grep -aq JetBrainsMono "$TMP/out.pdf"; then
    mv "$TMP/out.pdf" "$OUT"
    echo "완료: $OUT"
    exit 0
  fi
done
echo "실패: 글꼴이 든 PDF 를 만들지 못했습니다. 인터넷 연결과 Chrome 을 확인하세요. (기존 PDF 는 그대로)" >&2
exit 1
