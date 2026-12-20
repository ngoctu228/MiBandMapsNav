# SPEC.md — MiBandMapsNav (Beta v0.9.0)

> Tài liệu đặc tả kỹ thuật cho hệ thống dẫn đường thời gian thực giữa **iPhone (iOS SwiftUI)** và **Xiaomi Smart Band 8 Pro (Xiaomi Vela QuickApp `.rpk`)**.

---

## 1. Tổng quan & Mục tiêu

**MiBandMapsNav** giải quyết bài toán dẫn đường turn-by-turn lên màn hình **Xiaomi Smart Band 8 Pro** từ iPhone mà không cần máy Mac cục bộ, không cần Jailbreak và không phụ thuộc vào Google Directions API Key:

1. **Ứng dụng đồng hồ (`band-quickapp/` → `MiBandNav.rpk`)**:
   - Giao diện AMOLED nền đen `#000000` thiết kế riêng cho độ phân giải `336×480` (`designWidth: 336`) của Band 8 Pro.
   - Hiển thị mũi tên rẽ cỡ lớn, khoảng cách tới ngã rẽ, thanh tiến độ, tên đường tiếng Việt, tốc độ (`km/h`), ETA, chặng kế tiếp và rung phản hồi (`@system.vibrator`).
2. **Ứng dụng iPhone (`MiBandMapsNav/` + `ShareExtension/` → `MiBandMapsNav.ipa`)**:
   - Tìm kiếm địa điểm và dẫn đường đa nguồn miễn phí: **OpenStreetMap (OSRM + Nominatim)**, **Apple Maps (`MKDirections` + `MKLocalSearch`)**, **Google Directions API** (tùy chọn), giải mã link chia sẻ Google Maps (`maps.app.goo.gl`, Plus Code, tọa độ) và **Simulation Mode**.
   - Đẩy dữ liệu song song qua 2 kênh:
     - **Kênh chính (Real-time `.rpk`):** MiWear BLE (`FE95`) + `miwear-auth` + Interconnect JSON (`type = 20`).
     - **Kênh dự phòng (ANCS):** Local Notification tối giản cho màn hình nhỏ (`⬅️ 150m • RẼ TRÁI`).

---

## 2. Cấu trúc thư mục hiện tại

```text
MiBandMapsNav/
├── .github/workflows/build-ios.yml          # CI: Node test + aiot-toolkit (.rpk) + XcodeGen + unsigned .ipa
├── .gitignore
├── project.yml                              # Đặc tả XcodeGen (iOS 16.0+, Swift 5.9, libsqlite3)
├── README.md
├── SPEC.md                                  # Tài liệu đặc tả này
├── band-quickapp/                           # Xiaomi Vela QuickApp (com.mibandmaps.nav)
│   ├── package.json                         # aiot-toolkit ^2.0.5, Node test script
│   ├── tests/quickapp.test.js               # Unit test cho navCore.js
│   └── src/
│       ├── manifest.json                    # designWidth: 336, pages/nav, pages/sync
│       ├── app.ux                           # Khởi tạo interconnectBridge ở onCreate
│       ├── common/
│       │   ├── logo.png                     # Icon 96x96 RGBA
│       │   ├── navCore.js                   # Format khoảng cách, DIR_META, normalizeNavPayload
│       │   └── interconnectBridge.js        # @system.interconnect + @system.storage + @system.vibrator
│       └── pages/
│           ├── nav/nav.ux                   # Màn hình dẫn đường real-time (336x480)
│           └── sync/sync.ux                 # Màn hình trạng thái kết nối & Ping test
├── Shared/
│   ├── AppConstants.swift                   # App Group, URL Scheme, UserDefaultsKeys, rpkPackageName
│   └── SharedRoutePayload.swift             # Lưu/đọc payload chia sẻ giữa ShareExtension & App
├── ShareExtension/
│   ├── Info.plist
│   ├── ShareExtension.entitlements
│   └── ShareViewController.swift            # Nhận URL/Text từ Google Maps Share Sheet
└── MiBandMapsNav/
    ├── Info.plist                           # BLE, Location Always, BackgroundModes, UTImportedTypeDeclarations
    ├── MiBandMapsNav.entitlements           # App Group: group.com.mibandmaps.nav
    ├── Resources/.gitkeep                   # Nơi CI chép MiBandNav.rpk trước khi chạy xcodegen
    ├── Assets.xcassets/                     # AccentColor + AppIcon 1024x1024
    ├── App/MiBandMapsNavApp.swift           # TabView ("Dẫn đường", "Vela & RPK") + Deep link
    ├── Models/Models.swift                  # ManeuverType, NavigationStep, StreetNameCleaner, RouteProvider...
    ├── Managers/
    │   ├── BLEManager.swift                 # CoreBluetooth + BLE V1/V2 + Auth + RPK Install + Interconnect
    │   ├── XiaomiRpkManager.swift           # Điều phối luồng nav_update / nav_stop / ACK tới .rpk
    │   ├── NavigationManager.swift          # CLLocationManager ngầm, GPS speed, mock 5s, dual output
    │   └── NotificationDispatcher.swift     # ANCS Local Notification (mốc 300m/100m/30m, max 10 logs)
    ├── Services/
    │   ├── PlaceSearchService.swift         # Tìm kiếm địa điểm kết hợp MKLocalSearch + OSM Nominatim
    │   ├── GoogleDirectionsService.swift    # Multi-provider: Auto (OSRM -> Google -> Apple), OSRM, Apple, Google, Mock
    │   ├── RouteLinkParser.swift            # Giải mã maps.app.goo.gl, !3d!4d, @lat,lng, Plus Code
    │   ├── AuthKeyExtractor.swift           # Helper chuẩn hóa Hex + extractor dự phòng
    │   ├── XiaomiVelaCrypto.swift           # ProtobufWireCodec + AES-CCM/HMAC/HKDF legacy helper
    │   └── MiWear/
    │       ├── MiWearCrypto.swift           # CRC16/ARC, CRC32, MD5, HKDF("miwear-auth"), AES-CTR/CCM
    │       ├── MiWearFrameCodec.swift       # Khung L1 0xA5A5 (V2) & khung 00 00 02 01/02 (V1)
    │       ├── MiWearProtobuf.swift         # Zero-dependency ProtoWriter/ProtoReader & WearPacket builders
    │       ├── MiWearHandshakeGate.swift    # Chờ CCCD Notify & SessionConfig
    │       ├── MiWearPacketWaiter.swift     # Async continuation + timeout theo predicate
    │       ├── MiWearInstallSupport.swift   # Đóng gói Mass Block [0x00, 0x40] + phân mảnh <=880B + ZIP reader
    │       └── MiFitnessFolderParser.swift  # Quét thư mục Mi Fitness / MHWCahe / ZIP / SQLite+WAL / bplist00
    └── Views/
        ├── ContentView.swift                # Dashboard dẫn đường + Preview màn hình Band 8 Pro + Search
        ├── MapPreviewView.swift             # MKMapView dark mode vẽ polyline lộ trình
        ├── VelaLabView.swift                # Lấy AuthKey, cài/xuất .rpk, GATT explorer, BLE Console
        ├── DocumentPicker.swift             # Native UIDocumentPickerViewController (fix bug iOS 18+ folder)
        └── SettingsView.swift               # Cấu hình RouteProvider, API Key, RPK/ANCS toggles
```

---

## 3. Đặc tả kỹ thuật các phân hệ

### 3.1. Giao thức BLE & Xác thực MiWear (`BLEManager` + `MiWear/*`)
- **Service chính:** `0000FE95-0000-1000-8000-00805F9B34FB`
- **Tự động nhận diện Transport (`resolveXiaomiTransportEndpoints()`):**
  - **BLE V1 (`XiaomiBLETransportMode.bleV1Packet`)** — xác nhận qua log trên `Xiaomi Smart Band 8 Pro E254` (`lchz.watch.m67gl`):
    - Notify: `00000051`, Write: `00000052`, Mass Write: `00000054` (hoặc fallback `00000052`).
    - Framing: `00 00 02 02 <WearPacket>` (Plain) và `00 00 02 01 <AES-128-CCM ciphertext + 4B tag>` (Encrypted).
    - Auth Step 3 DeviceInfo: `{ #1 = 2 }` (iOS).
  - **BLE V2 (`XiaomiBLETransportMode.velaV2L1`)** — cho Band 9 / 10 / 11:
    - Notify/Write: `0000005E` & `0000005F`.
    - Framing L1: `0xA5A5 | type | seq | bodyLen(LE) | crc16_arc(LE) | body`.
    - Auth Step 3 DeviceInfo: `{ #1 = 1, #2 = float(18.0), #3 = "iPhone", #4 = 224, #5 = region }`.
- **Trình tự bắt tay `miwear-auth`:**
  1. Step 1 (`type=1, id=26`): Gửi `phoneNonce` (16B).
  2. Step 2 (`type=1, id=26`): Nhận `watchNonce` (16B) + `watchHMAC` (32B). Dẫn xuất khóa 64B qua HKDF-SHA256 (`salt = phoneNonce || watchNonce`, `ikm = authKey`, `info = "miwear-auth"`) thành `decKey`, `encKey`, `decNonce`, `encNonce`. Kiểm tra `watchHMAC == HMAC-SHA256(decKey, watchNonce || phoneNonce)`.
  3. Step 3 (`type=1, id=27`): Gửi `phoneHMAC` + `encryptedDeviceInfo` (AES-128-CCM, `counter=0`).
  4. Probe `GetDeviceInfo (type=2, id=2)` và `GetAppList (type=20, id=0)`.

### 3.2. Giao thức Interconnect JSON (`iPhone ↔ MiBandNav.rpk`)
Truyền qua `WearPacket` `type = 20, subtype = 8` (Phone → Watch) và `subtype = 9` (Watch → Phone) với `packageName = "com.mibandmaps.nav"`.

- **Ping / Pong:**
  - Phone → Band: `{"cmd": "ping"}`
  - Band → Phone: `{"cmd": "pong", "version": "0.9.0-beta", "rxCount": <int>, "active": <bool>}`
- **Cập nhật dẫn đường real-time (`nav_update`):**
  ```json
  {
    "cmd": "nav_update",
    "seq": 5,
    "dir": "turn_left",
    "dist": 150,
    "stepDist": 300,
    "act": "RẼ TRÁI",
    "road": "Lê Văn Lương",
    "nextDir": "turn_right",
    "nextRoad": "Khuất Duy Tiến",
    "eta": "7 phút",
    "rem": 1850,
    "spd": 42,
    "src": "OSRM",
    "vib": 1
  }
  ```
  - Band trả lời: `{"cmd": "nav_ack", "seq": 5}`.
  - `vib`: `0` = không rung, `1` = rung ngắn (`short` tại các mốc 300m / 100m / 30m / qua ngã rẽ), `2` = rung dài (`long` khi tới đích).
- **Dừng dẫn đường (`nav_stop`):**
  - Phone → Band: `{"cmd": "nav_stop", "reason": "Đã dừng dẫn đường"}`
  - Band → Phone: `{"cmd": "nav_stop_ack"}`

### 3.3. Hệ thống định tuyến đa nguồn (`GoogleDirectionsService` + `PlaceSearchService`)
| Nguồn (`RouteProvider`) | Cơ chế | Yêu cầu Key |
| :--- | :--- | :--- |
| `.auto` *(Mặc định)* | OSRM (`router.project-osrm.org`) → Google (nếu có key) → Apple `MKDirections` | Không |
| `.osrm` | Geocode (`CLGeocoder` → OSM Nominatim → `MKLocalSearch`) + OSRM `steps=true` | Không |
| `.appleMaps` | Geocode + `MKDirections` (`.automobile` / `.walking`) | Không |
| `.googleMaps` | Google Directions API (nếu có key), hoặc tự fallback sang OSRM/Apple khi không có key | Tùy chọn |
| Simulation Mode | Lộ trình mẫu 6 chặng, đẩy mỗi 5 giây qua các mốc 300m → 100m → 30m | Không |

### 3.4. Quy trình CI/CD (`.github/workflows/build-ios.yml`)
1. Chạy `node --test tests/quickapp.test.js` kiểm tra logic `band-quickapp`.
2. Cài `aiot-toolkit` và chạy `npm run build` để biên dịch + ký `MiBandNav.rpk`, sau đó copy vào `MiBandMapsNav/Resources/MiBandNav.rpk`.
3. Cài `xcodegen` và chạy `xcodegen generate`.
4. Build `Release` unsigned (`iphoneos`) bằng `xcodebuild build` với `CODE_SIGNING_ALLOWED=NO`.
5. Đóng gói `Payload/MiBandMapsNav.app` thành `build/MiBandMapsNav.ipa`, upload artifact và xuất bản lên GitHub Release (`latest` hoặc tag `v*`).

---

## 4. Trạng thái hiện tại & Các điểm cần hoàn thiện tiếp

- **Đã hoàn thành (Code local chưa commit/chưa chạy CI):**
  - Toàn bộ cấu trúc QuickApp `band-quickapp/` (`336×480`), bộ test JS, và CI build `.rpk` + `.ipa`.
  - Toàn bộ bộ giao thức `MiWear/*` hỗ trợ song song BLE V1 (`0051/0052`) và BLE V2 (`005E/005F`), lấy AuthKey từ thư mục `Mi Fitness / MHWCahe` (`MiFitnessFolderParser`), cài/xuất `.rpk`, và đẩy chỉ đường real-time + ANCS fallback.
  - Giao diện SwiftUI mới gồm Live Map Preview (`MKMapView`), tìm địa điểm miễn phí (`MKLocalSearch` + Nominatim), chọn nguồn bản đồ (`Auto` / `OSRM` / `Apple` / `Google`).
- **Điểm cần lưu ý / Nợ kỹ thuật:**
  - Chưa chạy kiểm thử biên dịch trên macOS/Xcode và Node.js cho phiên bản Beta mới nhất (do đang phát triển trên Windows).
  - Trên máy Band 8 Pro bản Global (`lchz.watch.m67gl`), firmware có thể khóa dịch vụ `THIRDPARTY_APP (type=20)` qua BLE; luồng truyền Mass trên BLE V1 (`0054`) cần kiểm chứng thực tế trên thiết bị hoặc dùng nút **Xuất `.rpk`** cài qua AstroBox/Mi Fitness Mod.
  - Còn 2 module helper cũ (`AuthKeyExtractor.swift`, `XiaomiVelaCrypto.swift`) song song với `MiWear/*` (không xung đột nhưng có thể dọn gọn ở bản sau).
  - Chưa có target XCTest trong `project.yml` để chạy unit test tự động cho Swift trên CI.
