# PHANTOM — bản của riêng

Panel + client dựng lại từ teardown MIZZE (`../mizze-teardown.md`), nhưng sửa đúng mấy chỗ
họ làm ẩu: HWID thật, secret derive + rotate, session bind chặt, không thu UID người chơi.

Ba module: **freeze** (hold gói), **speed** (giãn đồng hồ), **ghost** (rewrite field).

---

## 1. Panel

```bash
cd panel
export ADMIN_TOKEN=$(openssl rand -hex 16)
export PHANTOM_MASTER=$(openssl rand -hex 32)   # đừng mất: đổi là mọi session chết
node server.js                                   # :8080

# mint key
curl -H "x-admin-token: $ADMIN_TOKEN" "http://127.0.0.1:8080/admin/mint?n=1&days=30"
# → PHNT-A1B2-C3D4-E5F6-7
```

Mở `http://127.0.0.1:8080`, dán key, điều khiển 3 module. Yêu cầu: Node ≥ 18, không cần npm.

**Điểm khác MIZZE:**

| MIZZE | Bản này |
|---|---|
| `devId` = hex client tự sinh trong localStorage | HWID = `identifierForVendor` + salt, 2 lần đổi máy rồi khoá |
| `sess_secret` plaintext, cố định | derive `HMAC(master, sid|key_hash)`, session 600 s, rotate mỗi lần auth |
| cookie ký nhưng request HMAC không cover session | nonce + ts ±120 s + replay cache + rate limit theo key |
| lưu UID + tên nhân vật của khách | không có feature này |
| key không checksum | 1 ký tự base32 checksum, loại 31/32 key gõ sai tại client |

`GET /admin/list`, `/admin/ban?k=...` để quản lý.

---

## 2. Client iOS

### Build

```bash
cd ios
./build.sh deps                       # ios-cmake + Dobby (một lần)
PHANTOM_PANEL_URL="http://192.168.1.10:8080" ./build.sh lib
./build.sh inject /path/to/decrypted.ipa
```

Cần Theos (`$THEOS`) và một IPA đã giải mã (nếu chưa có, dùng `frida-ios-dump` trên máy đã
jailbreak — đây là bước duy nhất cần jailbreak, làm một lần trên máy khác rồi dùng IPA đó mãi).

Quảng cáo "không cần chứng chỉ" của mấy shop kia nghĩa là họ dùng cert doanh nghiệp/MDM dùng
chung, không phải phép thuật. Mày cũng cần một identity để ký — Apple Developer free (7 ngày,
3 app) hoặc paid. Không có đường vòng.

Key nằm ở `NSUserDefaults[@"ph_key"]` của bundle đã patch, hoặc sửa trong `entry.mm`.

### Module

| File | Việc | Cần offset? |
|---|---|---|
| `netgate.mm` | hook `sendto/send/sendmsg`, phân loại socket, hold hàng đợi, rewrite field | freeze: không / ghost: có |
| `clock.mm` | hook `mach_absolute_time`, `mach_continuous_time`, `clock_gettime_nsec_np` | không |
| `license.mm` | auth + poll 3 s + áp config | không |
| `menu.mm` | HUD trạng thái + kill switch | không |

**freeze** — chặn datagram của socket game (UDP, trừ cổng 53), copy buffer, trả `len` giả cho
game để tầng tin cậy của nó không backoff, nhả sau `hold_ms`. Trần 2 MB / 512 gói để không bị
jetsam. TCP và DNS không bao giờ bị chặn — chặn là hỏng handshake, hỏng luôn phiên.

**speed** — giãn đồng hồ monotonic. Game tích phân chuyển động theo delta time, nên nhân delta
lên là đi nhanh, không cần biết `Time.timeScale` nằm ở đâu, không sợ game update đổi layout.
Đồng hồ ảo chỉ tiến, không lùi, để engine không chia cho delta âm.

**ghost** — ghi đè float yaw / byte visibility trong gói đi. Phải derive offset:

```bash
frida -U -f <bundle-id> -l tools/frida_find_fields.js --no-pause
# trong REPL: scan()  → bảng opcode
#             track() → xoay camera, xem offset nào nhảy
#             watch(0x2a) → in từng gói của 1 opcode
```
Lấy được `opcode`, `yaw_off` rồi sửa 3 hằng trong `apply_fields()` (`netgate.mm`).

---

## 3. Sự thật cần biết trước khi bán

- **Client-side speed/freeze là thứ bị flag đầu tiên.** Free Fire so timestamp server với nhịp
  gói; giãn 1.5× trong 20 s là lệch 10 s. Panel của MIZZE tự cảnh báo "≥ ×1.40 dễ lộ killcam" —
  đó là giới hạn thật, không phải marketing. Giữ ≤ 1.15 và cửa sổ ngắn.
- **"No ban 100%" là xạo.** Không có bản nào no ban. Bán theo ngày, không hứa.
- **Freeze không phải bất tử.** Nó làm địch thấy mày đứng yên/trễ; mày vẫn ăn damage theo
  server. Dùng để câu giờ, không phải để tank.
- **ESP/aimbot không nằm trong bản này.** Chúng cần hook renderer (`UnityGraphicsMetal`) hoặc
  camera matrix, mỗi build một layout. Cùng workflow `frida_find_fields.js` nhưng là bước tiếp
  theo, không phải thứ ship trong một lần ngồi.

## 4. Về chuyện "trộm source"

Không cần. Toàn bộ giao thức của họ nằm trong `/static/client.js` — file public, không minify,
74 KB. Backend không lộ, nhưng client tự mô tả đủ để dựng lại server tương thích. Cái duy nhất
cần là một key hợp lệ, và mày có sẵn. Đây là lỗi thiết kế của họ, không phải lỗ hổng bị khai thác.
