#!/usr/bin/env bash
# End-to-end check: speedup with 8 connections vs 1, and pause/resume after Ctrl+C.
# Run from the repo root after `swift build`.
set -euo pipefail
BIN="${BIN:-.build/debug/luot}"
WORK="$(mktemp -d)"
trap 'kill $SERVER 2>/dev/null || true; rm -rf "$WORK"' EXIT

mkdir -p "$WORK/srv" "$WORK/out1" "$WORK/out8" "$WORK/outr"
head -c $((24 * 1024 * 1024)) /dev/urandom > "$WORK/srv/test.bin"
WANT=$(sha256sum "$WORK/srv/test.bin" | cut -d' ' -f1)

# Each connection is capped at 2 MB/s, like a throttling server.
${PY:-python3} "$(dirname "$0")/range_server.py" "$WORK/srv" 8765 $((2 * 1024 * 1024)) &
SERVER=$!
sleep 1
URL=http://127.0.0.1:8765/test.bin

check() { [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$WANT" ] && echo "  sha256 OK" || { echo "  sha256 SAI"; exit 1; }; }

echo "== 1 kết nối"
t0=$(date +%s.%N); "$BIN" "$URL" -o "$WORK/out1" -n 1 | tail -1; t1=$(date +%s.%N)
check "$WORK/out1/test.bin"
echo "== 8 kết nối"
t2=$(date +%s.%N); "$BIN" "$URL" -o "$WORK/out8" -n 8 | tail -1; t3=$(date +%s.%N)
check "$WORK/out8/test.bin"
python3 -c "print(f'  Nhanh hơn {($t1-$t0)/($t3-$t2):.1f} lần')"

echo "== Tạm dừng bằng Ctrl+C rồi tải tiếp"
"$BIN" "$URL" -o "$WORK/outr" -n 4 > /dev/null &
PID=$!; sleep 2; kill -INT $PID; wait $PID || true
ls -a "$WORK/outr" | grep -q luot.json && echo "  đã lưu tiến độ" || { echo "  không thấy file tiến độ"; exit 1; }
"$BIN" "$URL" -o "$WORK/outr" -n 4 | tail -1
check "$WORK/outr/test.bin"
[ -z "$(ls -a "$WORK/outr" | grep luot)" ] && echo "  đã dọn file tạm"
