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

## Công cụ thường dùng và thanh tiêu đề

Thanh chính ưu tiên chọn màn hình, mở riêng từng màn hình hoặc tất cả, Vừa cửa sổ, toàn màn hình, điều khiển bàn phím/chuột, chat, gửi tệp, chia sẻ clipboard và ngắt kết nối. Mỗi nút có tên; không dùng hai biểu tượng Fit/con trỏ đơn lẻ như trước.

**Tùy chọn khác** mặc định đóng, chứa 100%, làm mượt, con trỏ, wallpaper, ánh xạ phím, nhả phím, lịch sử clipboard, âm thanh/âm lượng, chất lượng ảnh, chụp/quay và lệnh máy từ xa. Đây là cách trình bày cuối theo yêu cầu thu gọn của người dùng; không đưa tất cả mục nâng cao lên thanh chính. Khởi động lại và đổi chiều vẫn có xác nhận.

Nhấp đôi vùng trống trên thanh tiêu đề: cửa sổ lấp đầy `visibleFrame` của màn hình Mac hiện tại, đồng thời ảnh remote chuyển về Fit. Áp dụng cửa sổ chính và cửa sổ màn hình riêng; không đổi cài đặt double-click toàn hệ thống. Đây là phóng cửa sổ trong desktop hiện tại, không tạo Space toàn màn hình.
