#!/usr/bin/env bash
# End-to-end HLS check: encrypted + clear stream, master playlist, checksum of joined output.
# Needs: python3, openssl. Run from the repo root after `swift build`.
set -euo pipefail
BIN="${BIN:-.build/debug/luot}"
WORK="$(mktemp -d)"
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$WORK"' EXIT
S="$WORK/srv"; mkdir -p "$S/enc" "$S/clear" "$WORK/out"

KEY=000102030405060708090a0b0c0d0e0f
printf "$(echo $KEY | sed 's/../\\x&/g')" > "$S/enc/key.bin"
: > "$WORK/expected.enc"; : > "$WORK/expected.clear"
N=24
{
  echo "#EXTM3U"; echo "#EXT-X-VERSION:3"; echo "#EXT-X-MEDIA-SEQUENCE:5"
  echo '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"'
} > "$S/enc/index.m3u8"
{ echo "#EXTM3U"; echo "#EXT-X-VERSION:3"; } > "$S/clear/index.m3u8"
for i in $(seq 0 $((N-1))); do
  head -c $((188 * (500 + i))) /dev/urandom > "$WORK/seg$i.ts"
  cat "$WORK/seg$i.ts" >> "$WORK/expected.enc"; cat "$WORK/seg$i.ts" >> "$WORK/expected.clear"
  seq_no=$((5 + i))
  IV=$(printf '%032x' $seq_no)   # no IV attribute: IV = media sequence number
  openssl enc -aes-128-cbc -K $KEY -iv $IV -in "$WORK/seg$i.ts" -out "$S/enc/seg$i.ts"
  cp "$WORK/seg$i.ts" "$S/clear/seg$i.ts"
  printf '#EXTINF:4.0,\nseg%d.ts\n' $i >> "$S/enc/index.m3u8"
  printf '#EXTINF:4.0,\nseg%d.ts\n' $i >> "$S/clear/index.m3u8"
done
echo "#EXT-X-ENDLIST" | tee -a "$S/enc/index.m3u8" >> "$S/clear/index.m3u8"
cat > "$S/master.m3u8" <<M
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=500000,RESOLUTION=640x360
clear/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720
enc/index.m3u8
M

${PY:-python3} "$(dirname "$0")/range_server.py" "$S" 8766 $((50 * 1024 * 1024)) &
SERVER=$!
sleep 1

check() { cmp -s "$1" "$2" && echo "  đúng từng byte" || { echo "  SAI"; exit 1; }; }

echo "== Luồng mã hoá AES-128"
"$BIN" http://127.0.0.1:8766/enc/index.m3u8 -o "$WORK/out" | tail -1
check "$WORK/out/index.ts" "$WORK/expected.enc"
echo "== Luồng không mã hoá"
"$BIN" http://127.0.0.1:8766/clear/index.m3u8 -o "$WORK/out" | tail -1
check "$WORK/out/index (1).ts" "$WORK/expected.clear"
echo "== Master playlist, liệt kê chất lượng và chọn chất lượng cao nhất"
"$BIN" http://127.0.0.1:8766/master.m3u8 --list
rm -f "$WORK/out"/*
"$BIN" http://127.0.0.1:8766/master.m3u8 -o "$WORK/out" | tail -1
check "$WORK/out/master.ts" "$WORK/expected.enc"
[ -z "$(ls -a "$WORK/out" | grep '\.hls')" ] && echo "  đã dọn file tạm"
echo "== Thiếu mảnh trên server (404): mặc định thất bại, --skip-missing thì bỏ qua và báo"
mkdir -p "$S/gap"
{ echo "#EXTM3U"; for i in $(seq 0 $((N-1))); do printf '#EXTINF:4.0,\nseg%d.ts\n' $i; [ $i -ne 7 ] && cp "$S/clear/seg$i.ts" "$S/gap/seg$i.ts"; done; echo "#EXT-X-ENDLIST"; } > "$S/gap/index.m3u8"
rm -f "$WORK/out"/*
OUT=$("$BIN" http://127.0.0.1:8766/gap/index.m3u8 -o "$WORK/out" | tr '\r' '\n' || true)
echo "$OUT" | grep -aq "Lỗi" && echo "  mặc định báo lỗi" || { echo "  KHÔNG báo lỗi"; exit 1; }
"$BIN" http://127.0.0.1:8766/gap/index.m3u8 -o "$WORK/out" --skip-missing | tr '\r' '\n' | grep -a "Cảnh báo" | head -1
EXPECT=$(( $(stat -c %s "$WORK/expected.clear") - $(stat -c %s "$WORK/seg7.ts") ))
[ "$(stat -c %s "$WORK/out/index.ts")" = "$EXPECT" ] && echo "  file có kích thước đúng (thiếu đúng 1 mảnh)" || { echo "  kích thước SAI"; exit 1; }
