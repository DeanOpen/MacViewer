# MacViewer Personal

Bản dành cho MacBook Pro M1 Pro với màn Retina và màn ngoài. Giữ nguyên lõi DeanOpen/MacViewer, thêm lớp cửa sổ độc lập cho từng màn hình remote.

## Sử dụng

1. Build bằng `./personal/build.sh release`, mở `dist/MacViewer.app`.
2. Kết nối như bình thường. Máy bên kia cần chia sẻ desktop có đủ hai màn hình và gửi metadata màn hình.
3. Trong phiên, thanh công cụ hiện trực tiếp những mục thường dùng, có nhãn rõ ràng. Trang chính chỉ hiện hướng dẫn ngắn. Hàng **Màn hình từ xa** có nút chọn từng màn hình, nút **Mở màn hình … riêng, vừa cửa sổ** và nút mở tất cả màn hình trong cửa sổ riêng. Khi chưa có metadata, app giải thích rõ thay vì ẩn các lựa chọn.
4. Mỗi màn hình remote mở trong một cửa sổ luôn **Fit to window**. Hai cửa sổ đầu được đặt lên hai màn hình Mac. Có thể kéo, thu phóng hoặc bật toàn màn hình từng cửa sổ.
5. Nút **Sắp xếp cửa sổ màn hình** trong cửa sổ con sắp xếp lại cửa sổ. Đóng cửa sổ con chỉ đóng phần xem đó; ngắt kết nối đóng tất cả cửa sổ của phiên.

Fit giữ tỉ lệ và hiện toàn bộ ảnh, kể cả taskbar. Viền đen là bình thường nếu tỉ lệ khung hình khác nhau. Độ rõ phụ thuộc độ phân giải và chất lượng ảnh mà máy bên kia gửi; fit không thể khôi phục chi tiết đã bị giảm ở nguồn.

Các cửa sổ con không phụ thuộc bộ chọn màn hình hay Fit/Actual của tab chính. Chúng dùng chung quyền điều khiển, luồng input, ánh xạ ⌘→Ctrl và một kết nối. Con trỏ của máy remote vẫn là **một con trỏ chung**.

## Giữ lõi upstream

- Nguồn và commit chính xác trong `upstream.json`.
- Mã mới trong `Sources/MacViewer/Personal/`.
- Tám tệp upstream được gắn thêm điểm gọi nhỏ, đánh dấu `PERSONAL-HOOK:` và khai báo trong `hook_files`.
- Không sửa `Sources/UltraViewerProtocol/`, `ThirdParty/`, `Package.swift`.
- `python3 personal/check-upstream.py` so sánh với commit được ghim, kể cả tệp mới chưa track trong vùng lõi. Script kiểm tra danh sách tệp tích hợp; **không** chứng minh mọi dòng thay đổi đều nằm trong hook. Khi cập nhật vẫn cần review diff.
- Build cá nhân thêm `MacViewerPersonalBuild = true` vào bundle. App vẫn kiểm tra phiên bản upstream nhưng từ chối cài đè binary chính thức lên bản cá nhân. Luôn dùng `personal/build.sh` để có cờ này; chạy trực tiếp script đóng gói upstream sẽ tạo bản không có cờ bảo vệ.

Nguyên tắc này lấy từ cách tổ chức LeanKeys: cô lập phần cá nhân, ghim upstream, kiểm tra độ lệch lõi. Không sao chép bộ đồng bộ hai engine và lịch launchd của LeanKeys vì MacViewer chỉ có một upstream.

## Cập nhật từ upstream

Lưu hoặc commit các thay đổi đang làm trước khi cập nhật. Tạo một nhánh tích hợp để kiểm tra, không ghi đè bản đang dùng:

```sh
git fetch origin main --tags
git log --oneline "$(python3 -c 'import json; print(json.load(open("personal/upstream.json"))["commit"])')"..origin/main
git switch -c codex/sync-macviewer-YYYYMMDD
git merge --no-edit origin/main
```

Nếu xung đột, giữ hành vi upstream và gắn lại các điểm gọi cá nhân. Sau khi review thay đổi upstream, cập nhật `commit` và `tag` trong `personal/upstream.json` sang phiên bản vừa tích hợp; không sửa pin chỉ để che lỗi kiểm tra lõi. Sau đó:

```sh
python3 personal/check-upstream.py
swift test
./personal/build.sh release
```

Không có lịch tự cập nhật, tự push, tự merge vào main hoặc tự thay ứng dụng trong `/Applications`.

## Kiểm tra với phiên thật

- Remote có hai màn hình: mở hai cửa sổ, xác nhận đúng nội dung và đủ bốn góc/taskbar.
- Click bốn góc, kéo cửa sổ, cuộn và gõ tiếng Việt trên mỗi màn hình.
- Đổi bộ chọn màn hình ở tab chính: cửa sổ con giữ nguyên màn hình.
- Đổi focus giữa hai cửa sổ khi giữ Shift/Ctrl hoặc nút chuột: không để phím/nút bị giữ ở remote.
- Đổi độ phân giải, thứ tự, bố cục hoặc rút màn hình remote: không chuyển ngầm sang màn hình khác; nếu metadata không còn khớp, hiện trạng thái chờ.
- Rút màn ngoài của Mac: cửa sổ trở về màn còn lại. Thử full screen riêng từng cửa sổ; việc hiện hai Space toàn màn hình đồng thời phụ thuộc cài đặt macOS **Displays have separate Spaces**.
- Đóng một cửa sổ không ngắt phiên. Ngắt phiên phải đóng toàn bộ cửa sổ con.

Các bài kiểm thử tổng hợp không thay thế phần kiểm chứng này với UltraViewer/MacViewer đang chạy trên máy bên kia.

## Thanh công cụ phiên (một hàng)

`Màn hình: Tất cả | 1 | 2  ⧉ Tách` · `Xem ▾` · `Thao tác ▾` · `Chat & Tệp ▾` · `Clipboard` · nút **Chỉ xem / Đang điều khiển** · **Ngắt kết nối**.

- Hàng màn hình chỉ hiện khi máy bên kia có từ 2 màn hình. **Tách** mở mỗi màn hình trong một cửa sổ fit; nhấp phải một số để mở riêng màn đó.
- **Xem**: Vừa cửa sổ / Kích thước thật / Điểm ảnh gốc, làm mượt, con trỏ, wallpaper, mở từng màn hình, sắp xếp cửa sổ màn hình, toàn màn hình, mở máy này trong cửa sổ mới.
- **Thao tác**: Ctrl-Alt-Delete, khóa, khởi động lại (có xác nhận), nhả phím, gửi phím ⌘, ⌘ thành Ctrl, chất lượng ảnh, âm thanh và âm lượng, đổi chiều điều khiển.
- **Chat & Tệp** (kèm số tin chưa đọc): chat, gửi tệp, chụp và quay màn hình, thư mục ảnh chụp.
- Trước khi kết nối xong, thanh chỉ có tên máy và nút **Hủy**.

## Con trỏ và hình nền remote

Luôn tắt, không có công tắc (`PersonalPrivacy`): không vẽ con trỏ của máy bên kia (chỉ dùng con trỏ Mac), và gửi lệnh ẩn hình nền mỗi khi bật điều khiển. Muốn đổi lại thì sửa hằng số trong `Sources/MacViewer/Personal/PersonalPrivacy.swift`; các test upstream liên quan tự chạy lại khi hằng số bật.

## Kích thước hiển thị

- **Kích thước thật**: 1 pixel máy bên kia = 1 điểm trên Mac. Màn 1080p bên kia hiện đúng cỡ thật trên Retina.
- **Điểm ảnh gốc**: 1 pixel máy bên kia = 1 pixel vật lý (cách cũ của upstream; trên Retina nhỏ bằng một nửa).

## Trang chính và kết nối lại

- Không giới hạn chiều rộng. **Máy tính của tôi**: bấm ô của một máy để nhập mật khẩu ngay trên ô đó rồi Enter; nếu máy đang mở thì bấm là hiện tab.
- Mật khẩu UltraViewer **không bao giờ được lưu hay tự điền** (`PersonalPrivacy.savesPasswords = false`), vì mật khẩu bên Windows đổi sau mỗi lần khởi động lại. Mật khẩu bị từ chối: tab tự đóng, ô hỏi lại, không tự thử lại. Mật khẩu cũ còn trong Keychain từ trước không được dùng; xóa hết bằng **Cài đặt › Forget saved passwords**.
- Nhấp phải ô: kết nối bằng mật khẩu khác, đổi tên, quên mật khẩu đã lưu, xóa khỏi lịch sử.
- ⌘L: về trang chính và nhảy vào ô ID.
- **Cài đặt › Giao diện › Cỡ giao diện**: Nhỏ / Vừa / Lớn / Rất lớn, áp dụng cho trang chính, tab và thanh công cụ.

## Thanh menu và vòng đời app

- Biểu tượng trên thanh menu liệt kê phiên đang mở và máy quen; bấm là hiện hoặc kết nối. Tắt trong Cài đặt.
- Khi biểu tượng bật: đóng cửa sổ chính chỉ ẩn nó, phiên vẫn chạy. Bấm biểu tượng Dock hoặc **Mở MacViewer** để hiện lại. Thoát khi còn phiên đang mở sẽ hỏi một lần.

## Tách tab ra cửa sổ riêng

- Kéo tab ra ngoài cửa sổ, nhấp phải tab › **Mở trong cửa sổ mới**, menu **Xem**, hoặc ⌃⌥⌘N. Cửa sổ mở trên màn hình đang thả chuột, hoặc trên màn hình khác với cửa sổ chính.
- Tab vẫn nằm trên thanh tab, có biểu tượng cửa sổ; bấm vào thì đưa cửa sổ đó lên trước.
- Đóng cửa sổ riêng: phiên quay về tab, **không** ngắt kết nối. Ngắt kết nối thì đóng luôn cửa sổ riêng và các cửa sổ màn hình.
- Phím tắt menu Xem (⌃⌥⌘…) vẫn tác động lên tab đang chọn trong cửa sổ chính; trong cửa sổ riêng hãy dùng thanh công cụ của nó.

## Thanh tiêu đề

Nhấp đôi thanh tab/thanh tiêu đề (hoặc **Xem › Ôm cửa sổ theo màn hình remote**): ảnh remote chuyển về Fit và cửa sổ bung lớn nhất có thể trong `visibleFrame` của màn hình Mac hiện tại **mà vẫn đúng tỉ lệ màn hình remote**, đặt giữa, nên không còn viền đen do tỉ lệ. Có thể hở một chút desktop Mac ở hai bên hoặc trên dưới. Chưa có ảnh remote thì cửa sổ lấp đầy `visibleFrame`. Áp dụng cho cửa sổ chính, cửa sổ phiên tách riêng và cửa sổ màn hình riêng.
