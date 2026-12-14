# Lướt

Trình tải tăng tốc cho macOS: tải đa luồng bằng phân đoạn động (HTTP Range), tạm dừng và tải tiếp, bắt link từ trình duyệt.

## Hiện có
- `LuotCore`: lõi tải phân đoạn động, resume, tự thử lại, giới hạn tốc độ.
- `luot`: công cụ dòng lệnh để thử lõi tải.

```sh
swift build
.build/debug/luot <url> -o ~/Downloads -n 8      # Ctrl+C để tạm dừng, chạy lại để tải tiếp
swift test
bash scripts/e2e.sh                              # đo tốc độ 1 vs 8 kết nối và kiểm tra resume
```
