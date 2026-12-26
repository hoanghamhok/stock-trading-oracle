# Sổ tay sự cố

Ba lỗi hay gặp ở hệ thống giao dịch, mỗi lỗi có bản sai chạy được, nguyên nhân và bản sửa. Tất cả tái hiện bằng một lệnh, số liệu dưới đây lấy từ chính lần chạy đó:

```powershell
.venv\Scripts\python incidents/reproduce.py
```

## 1. Bán quá số cổ phiếu đang có

**Hiện tượng.** Khách có 20.000 cổ nhưng hệ thống nhận hai lệnh bán, tổng 40.000 cổ.

**Nguyên nhân.** Thủ tục đọc số dư, thấy đủ, rồi mới ghi lệnh. Hai phiên cùng đọc trước khi phiên nào kịp ghi, nên cả hai đều thấy đủ. Oracle đọc không khoá: `SELECT` thường không chặn ai.

**Sửa.** Khoá tài khoản bằng `SELECT ... FOR UPDATE` rồi mới đọc số dư. Phiên thứ hai phải chờ, đọc lại thấy 0 và bị từ chối với `ORA-20107`. Ràng buộc `quantity >= held` trên bảng là lưới an toàn cuối cùng.

Code: [`01_ban_qua_so_du.sql`](../incidents/01_ban_qua_so_du.sql), bản đúng ở `pkg_trading.place_order`.

## 2. Deadlock

**Hiện tượng.** Thỉnh thoảng một lệnh bị `ORA-00060: deadlock detected`, thường vào lúc đông khách.

**Nguyên nhân.** Thủ tục khoá người mua trước, người bán sau. Khi A mua của B cùng lúc B mua của A, mỗi phiên giữ một khoá và chờ khoá kia. Oracle phát hiện sau vài giây và huỷ câu lệnh của một phiên.

**Sửa.** Mọi phiên khoá tài khoản theo `account_id` tăng dần, bất kể ai mua ai bán. Không bắt lỗi rồi thử lại, vì cách đó che nguyên nhân.

**Khi gặp ngoài thực tế:** mở file trace mà alert log chỉ tới, xem phần "Deadlock graph" để biết hai phiên giữ và chờ dòng nào, rồi tìm hai chỗ trong code khoá ngược thứ tự nhau.

Code: [`02_deadlock.sql`](../incidents/02_deadlock.sql).

## 3. Tra lịch sử lệnh chậm

**Hiện tượng.** Tìm lệnh của một khách trong một ngày phải quét cả bảng 1 triệu dòng, dù cột ngày đã có index.

| | Khối đọc | Thời gian | Cách đọc |
|---|---|---|---|
| `trunc(entered_at) = :ngay` | 12.348 | 19,1 ms | quét cả bảng |
| `entered_at >= :ngay and entered_at < :ngay + 1` | 2.750 | 2,1 ms | index theo ngày |
| thêm index `(account_no, entered_at, quantity)` | 3 | dưới 0,1 ms | chỉ đọc index |

**Nguyên nhân.** Index lưu giá trị của `entered_at`, không lưu `trunc(entered_at)`. Bọc cột trong hàm thì không dò được trên index.

**Sửa.** Viết điều kiện theo khoảng. Index mới đặt cột so sánh bằng (`account_no`) trước, cột so sánh khoảng (`entered_at`) sau, và thêm `quantity` để không phải quay lại bảng.

**Đổi lại:** mỗi index làm lệnh ghi chậm đi một chút, nên chỉ thêm khi câu tra cứu này chạy thường xuyên.
