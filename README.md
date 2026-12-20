# MiBandMapsNav Beta (.rpk + .ipa)

Hệ thống dẫn đường real-time gồm **2 thành phần đồng bộ trực tiếp** giữa **iPhone (`.ipa`)** và **Xiaomi Smart Band 8 Pro (`.rpk` trên Xiaomi Vela OS)**:

1. **`band-quickapp/` (`MiBandNav.rpk`)**: QuickApp viết cho màn hình `336×480` AMOLED của Xiaomi Smart Band 8 Pro (`designWidth: 336`), hiển thị real-time mũi tên rẽ cỡ lớn, khoảng cách còn lại, thanh tiến độ, tên đường tiếng Việt, tốc độ `km/h`, ETA và rung cảnh báo (`@system.vibrator`), nhận dữ liệu trực tiếp qua `@system.interconnect`.
2. **`MiBandMapsNav/` (`MiBandMapsNav.ipa`)**: App SwiftUI tối ưu thao tác một tay, **không cần Google Maps API Key**:
   - **Định tuyến đa nguồn miễn phí**:
     - **OpenStreetMap (OSRM)** + **Apple Maps (`MKDirections`)** (hoàn toàn miễn phí, không cần API key).
     - **Tìm kiếm địa điểm miễn phí** ngay trong ô *"Bạn muốn đi đâu?"* qua **Apple MapKit + OpenStreetMap Nominatim**.
     - **Google Maps Link & Share Extension**: Giải mã link rút gọn `maps.app.goo.gl`, Plus Code (`4C29+7PR`), tọa độ, hoặc dùng Google Directions API nếu bạn muốn thêm key riêng.
     - **Simulation Mode (5s/chặng)**: Test toàn bộ luồng tại nhà.
   - **2 kênh đẩy xuống Band song song**:
     - **Kênh 1 (Real-time `.rpk` Interconnect qua BLE)**: Hỗ trợ cả **BLE V1 (`0051/0052` trên Band 8 Pro)** và **BLE V2 (`005E/005F` trên Band 9/10/11)**, tích hợp sẵn trình lấy `AuthKey` từ thư mục `Mi Fitness / MHWCahe` (`MiFitnessFolderParser`) + cài `.rpk` qua BLE (hoặc xuất `.rpk` để cài qua AstroBox/Mod Mi Fitness nếu bản Global khóa `type=20`).
     - **Kênh 2 (ANCS Notification dự phòng)**: Đẩy thông báo siêu gọn (`⬅️ 150m • RẼ TRÁI` / `Vào: Lê Văn Lương`) để đảm bảo luôn có chỉ đường ngay cả khi Mi Fitness đang giữ kết nối.

---

## Cách Build trên GitHub Actions & Cài lên iPhone / Band 8 Pro

1. **Đẩy code lên GitHub** -> vào tab **Actions** (hoặc **Releases → `latest`**) để tải về cả 2 file:
   - `MiBandMapsNav.ipa` (đã nhúng sẵn `MiBandNav.rpk` bên trong).
   - `MiBandNav.rpk` (file rời nếu cần cài ngoài).
2. **Ký & cài `MiBandMapsNav.ipa` lên iPhone** bằng **SideStore / AltStore / Sideloadly / ESign / LiveContainer**.
   - *(Lưu ý với Apple ID miễn phí: nếu công cụ ký báo lỗi `ShareExtension`, bạn có thể bật "Use automatic bundle ID" trên Sideloadly hoặc bỏ chọn App Extension khi ký bằng ESign/SideStore.)*
3. **Lấy `AuthKey` từ Mi Fitness**:
   - Mở tab **Vela & RPK** trong app -> bấm **Chọn thư mục Mi Fitness / MHWCahe** (hoặc copy `MHWCahe` vào `Trên iPhone → MiBand Nav` rồi bấm **Quét thư mục app**).
4. **Cài `MiBandNav.rpk` lên Mi Band 8 Pro**:
   - **Vuốt tắt hẳn app Mi Fitness** khỏi đa nhiệm iPhone.
   - Trong tab **Vela & RPK**, kết nối tới Band 8 Pro -> bấm **Kết nối & Auth**.
   - Nếu firmware Band mở `type=20`, bấm **Cài / Cập nhật MiBandNav.rpk tích hợp sẵn**.
   - Nếu firmware Global stock chặn cài `.rpk` qua BLE (`type=20` không phản hồi), bấm **Xuất .rpk** để lấy file `MiBandNav.rpk` cài lên đồng hồ qua **AstroBox** hoặc **Mi Fitness Mod** trên Android (chỉ cần cài 1 lần, sau đó dùng iPhone hàng ngày bình thường!).
5. **Dẫn đường Real-time**:
   - Vào tab **Dẫn đường** -> nhập điểm đến hoặc **Chạy thử (5s)** -> chọn nguồn bản đồ (`Tự động`, `OSRM`, `Apple Maps`, `Google`) -> bấm **Bắt đầu dẫn đường**!
