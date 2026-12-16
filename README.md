# MiBandMapsNav — Đẩy chỉ đường Google Maps lên Xiaomi Smart Band 8 Pro (iOS)

Ứng dụng iOS (Swift / SwiftUI) tự động lấy lộ trình turn-by-turn từ Google Maps và đẩy lên màn hình **Xiaomi Smart Band 8 Pro** thông qua **ANCS (Apple Notification Center Service)** — được thiết kế để build hoàn toàn trên **GitHub Actions (`macos-latest`)** cho người dùng **Windows không có máy Mac**.

---

## 1. Kiến trúc kỹ thuật & Lý do lựa chọn

- **ANCS Local Notification thay vì hack Auth Key Xiaomi Vela:**
  - iOS không cho phép app thứ ba đọc trực tiếp thông báo của Google Maps.
  - Mi Band 8 Pro dùng giao thức Xiaomi Vela mới có mã hóa Auth Key, nhưng **hỗ trợ chuẩn ANCS của iOS** thông qua app Mi Fitness.
  - Do đó, app tự tính toán từng chặng rẽ (qua Google Directions API hoặc giả lập) và bắn **Local Notification tối giản** (`⬅️ 150m • Rẽ trái Lê Văn Lương`) để iOS tự động đẩy sang Mi Band 8 Pro.
- **CoreBluetooth (`BLEManager`):** Quét, tự động kết nối lại, kiểm tra thiết bị đã ghép đôi ở cấp hệ thống iOS và đọc Battery Service (`0x180F`) nếu thiết bị cho phép.
- **Đa dạng nguồn điểm đến:** Nhập trực tiếp địa chỉ/tọa độ, dán link `maps.app.goo.gl/...`, mở qua URL Scheme `mibandnav://route?q=...`, hoặc **Share Extension** ngay từ nút *Chia sẻ* trong Google Maps.
- **Chống spam thông báo:** Chỉ phát cảnh báo tại các mốc khoảng cách `300m`, `100m`, `30m`, khi vừa qua ngã rẽ và khi đến đích.
- **Simulation Mode (5 giây/chặng):** Chạy thử toàn bộ luồng đẩy thông báo lên Mi Band 8 Pro ngay tại nhà không cần ra đường hay cần Google API Key.

---

## 2. Hướng dẫn đẩy code lên GitHub & Build `.ipa` trên Windows

### Bước 1: Tạo repository trên GitHub & đẩy code
Mở PowerShell tại thư mục dự án `MiBandMapsNav`:

```powershell
git init
git add .
git commit -m "Initial MiBandMapsNav iOS app with XcodeGen & CI"
git branch -M main
git remote add origin https://github.com/<TEN_GITHUB_CUA_BAN>/MiBandMapsNav.git
git push -u origin main
```

### Bước 2: Chờ GitHub Actions build file `.ipa`
1. Mở repository trên trình duyệt -> chọn tab **Actions**.
2. Chọn workflow **Build Unsigned iOS IPA** đang chạy (hoặc bấm **Run workflow** để chạy thủ công).
3. Khi build xong (mất ~2–4 phút), cuộn xuống mục **Artifacts** và tải về file **`MiBandMapsNav-unsigned-ipa.zip`**.
4. Giải nén trên Windows để lấy file **`MiBandMapsNav.ipa`**.

---

## 3. Cài đặt lên iPhone bằng Sideloadly trên Windows

1. Tải và cài **Sideloadly** (bản Windows) và **iTunes / Apple Devices** bản cài trực tiếp từ Apple (tránh bản Microsoft Store nếu Sideloadly không nhận cáp).
2. Cắm iPhone vào PC qua cáp USB, mở khóa iPhone và bấm **Tin cậy (Trust)** máy tính này.
3. Mở **Sideloadly**:
   - Kéo thả file **`MiBandMapsNav.ipa`** vào biểu tượng IPA.
   - Điền **Apple ID** của bạn vào ô *Apple ID*.
   - Nếu gặp lỗi liên quan tới App Extension với Apple ID miễn phí, mở **Advanced Options** -> chọn **Use automatic bundle ID** (hoặc thử bật/tắt tùy chọn *Remove limitation on supported devices*).
   - Bấm **Start** và nhập mật khẩu Apple ID + mã xác thực 2FA nếu được hỏi.
4. Sau khi cài xong, trên iPhone vào **Cài đặt > Cài đặt chung > Quản lý VPN & Thiết bị**, chọn Apple ID của bạn và bấm **Tin cậy (Trust)**.
5. Bật **Chế độ nhà phát triển (Developer Mode)** nếu iOS 16+ yêu cầu (**Cài đặt > Quyền riêng tư & Bảo mật > Chế độ nhà phát triển**), khởi động lại máy nếu được hỏi.

*(Nếu máy bạn có **TrollStore** hoặc **AltStore**, bạn cũng có thể cài trực tiếp file `MiBandMapsNav.ipa` qua TrollStore/AltStore tương tự.)*

---

## 4. Cấu hình Mi Fitness & iPhone để hiển thị trên Mi Band 8 Pro

1. Mở ứng dụng **MiBand Nav** trên iPhone, cấp đầy đủ quyền:
   - **Bluetooth**: Cho phép.
   - **Thông báo (Notifications)**: Cho phép.
   - **Vị trí (Location)**: Chọn **Luôn luôn (Always)** để app hoạt động khi khóa màn hình lúc chạy xe.
2. Mở **Cài đặt iPhone > Bluetooth**, bấm vào chữ **`(i)`** bên cạnh **Xiaomi Smart Band 8 Pro**, đảm bảo mục **Chia sẻ thông báo hệ thống (Share System Notifications)** đang **BẬT**.
3. Mở app **Mi Fitness** trên iPhone:
   - Vào **Thiết bị (Device) > Thông báo ứng dụng (App notifications)**.
   - Bật **Thông báo ứng dụng**, sau đó tìm và **BẬT** cho **`MiBand Nav`** (nếu chưa thấy ngay, hãy bấm nút **Test Push** trong `MiBand Nav` trước 1 lần để iOS ghi nhận app vào danh sách thông báo).
4. **Mẹo test nhanh tại nhà:**
   - Bấm **Chạy thử (5s/chặng)** hoặc **Test Push**, sau đó **khóa màn hình iPhone** (ANCS của iOS đẩy thông báo lên đồng hồ nhanh và ổn định nhất khi màn hình iPhone tắt hoặc app chạy nền).
   - Cổ tay Mi Band 8 Pro sẽ rung và hiện thẻ chỉ đường dạng: `⬅️ 150m • Rẽ trái Lê Văn Lương`.

---

## 5. Cấu hình Google Directions API (khi chạy thực tế ngoài đường)

1. Tạo API Key trên Google Cloud Console và bật **Directions API**.
2. Mở app **MiBand Nav** -> bấm biểu tượng bánh răng (**Cài đặt**) -> dán API Key vào ô **Google Directions API**.
3. *(Tùy chọn)* Nếu chưa có Google API Key, bạn vẫn có thể bật **Dùng Apple Maps khi chưa có Google Key** trong Cài đặt để test dẫn đường GPS thực tế hoàn toàn miễn phí!
