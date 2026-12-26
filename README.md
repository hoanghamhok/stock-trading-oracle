# Hệ thống giao dịch chứng khoán thu nhỏ (Oracle PL/SQL, C# WinForms)

Đặt lệnh, phong toả tiền và chứng khoán, khớp lệnh, thanh toán T+2. Toàn bộ nghiệp vụ nằm trong package PL/SQL; màn hình WinForms chỉ gọi package và hiển thị kết quả.

Công ty, mã chứng khoán và khách hàng đều hư cấu.

![Màn hình giao dịch](docs/man-hinh.png)

## Hệ thống làm được gì

- **Lệnh LO** khớp liên tục theo giá rồi thời gian. **Lệnh ATC** khớp định kỳ tại một giá cho khối lượng lớn nhất.
- **Phong toả** tiền khi mua, chứng khoán khi bán; huỷ lệnh hoặc hết ngày thì trả lại.
- **Thanh toán T+2** theo ngày làm việc, bỏ qua cuối tuần và ngày nghỉ. Chứng khoán chưa về thì chưa bán được.
- **Kiểm tra lệnh:** biên độ 7%, bước giá, lô chẵn, trạng thái phiên, không tự khớp với chính mình.
- **Gửi lại không thành hai lệnh:** mỗi lần bấm nút có một mã riêng, gửi lại cùng mã thì trả về lệnh cũ.
- **Tự kiểm tra sổ sách:** view `v_integrity_issue` so số dư với sổ cái, phong toả với lệnh đang chờ, và tổng tiền, tổng cổ phiếu toàn hệ thống. View này phải luôn rỗng.

## Yêu cầu của JD và chỗ xem code

| Yêu cầu | Chỗ xem |
|---|---|
| Phát triển tính năng trên Oracle | [`sql/03_trading.sql`](sql/03_trading.sql), [`sql/04_day.sql`](sql/04_day.sql) |
| Phát hiện, sửa lỗi, bảo trì | [`incidents/`](incidents) và [`docs/so-tay-su-co.md`](docs/so-tay-su-co.md) |
| Tối ưu cơ sở dữ liệu | index chỉ chứa lệnh đang mở trong [`sql/01_tables.sql`](sql/01_tables.sql), ca 3 trong sổ tay sự cố |
| C# .NET | [`client/TradingRepository.cs`](client/TradingRepository.cs) |
| WinForms | [`client/MainForm.cs`](client/MainForm.cs) |

## Chạy thử

Cần Docker, Python 3.12, .NET SDK 10 (chỉ cho màn hình) và khoảng 5 GB RAM trống. Trong PowerShell, tại thư mục này:

```powershell
python -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python run.py up       # lần đầu mất vài phút để chép dữ liệu Oracle
.venv\Scripts\python run.py setup    # dựng schema, mở phiên 28/12/2026
.venv\Scripts\python run.py demo     # đặt 400 lệnh ngẫu nhiên
dotnet run --project client          # mở màn hình
```

| Lệnh | Việc làm |
|---|---|
| `run.py close` | khớp định kỳ, đóng phiên, sang ngày giao dịch tiếp theo |
| `run.py check` | kiểm tra sổ sách có khớp nhau không |
| `python incidents/reproduce.py` | tái hiện ba sự cố |

Kết nối bằng SQL Developer: `127.0.0.1`, cổng `15210`, service `FREEPDB1`, tài khoản `trading`, mật khẩu trong file `.env`.

## Thiết kế khoá

Nhiều người đặt lệnh cùng lúc là phần khó nhất. Mọi thủ tục khoá theo đúng một thứ tự:

1. mã chứng khoán;
2. các tài khoản liên quan, theo `account_id` tăng dần.

Không ai chờ khoá mã khi đang giữ khoá tài khoản, và mọi phiên khoá tài khoản theo cùng một chiều, nên không thể có vòng chờ lẫn nhau. Mọi kiểm tra số dư và trạng thái đều làm **sau** khi có khoá.

Cái giá phải trả: mỗi mã chỉ xử lý được một lệnh tại một thời điểm. Các mã khác nhau vẫn chạy song song.

## Kiểm thử

```powershell
.venv\Scripts\python -m pytest       # 36 test, dưới 1 phút; DỰNG LẠI schema nên mất dữ liệu demo
```

| Phần | Cách kiểm tra |
|---|---|
| Khớp liên tục | 4 bộ, mỗi bộ 150 lệnh ngẫu nhiên, kết quả phải giống hệt một sổ lệnh viết lại bằng Python theo cách đơn giản nhất |
| Khớp định kỳ | 5 bộ, mỗi bộ 40 lệnh; thử mọi giá có thể: không giá nào khớp được nhiều hơn giá SQL chọn |
| Nhiều phiên | 12 phiên, mỗi phiên 60 lượt đặt hoặc huỷ trên 4 mã, sổ sách vẫn khớp |
| Đúng lúc nguy hiểm | một phiên giữ khoá để ép hai phiên khác vào tình huống tiêu trùng tiền và deadlock |
| Lớp C# | [`client-check`](client-check): đặt, gửi lại, huỷ, dịch lỗi, chạy với Oracle thật |

Để chắc test có tác dụng, tôi cố tình làm sai sáu chỗ trong PL/SQL. Lúc đầu hai lỗi về khoá lọt qua vì test nhiều phiên chỉ dựa vào may rủi; thêm hai test "đúng lúc nguy hiểm" thì cả sáu đều bị bắt.

## Giới hạn

- Tự khớp lệnh trong nội bộ. Công ty chứng khoán thật chuyển lệnh lên Sở giao dịch.
- Chưa có đăng nhập: màn hình cho chọn bất kỳ tài khoản nào. Client nối thẳng vào database, đúng kiểu WinForms hai lớp cũ; hệ thống mới nên có lớp dịch vụ ở giữa.
- Chưa có phiên ATO, lệnh thị trường, sửa lệnh, lô lẻ, ký quỹ hay ứng trước tiền bán.
- Chứng khoán về vào đầu ngày T+2, còn thực tế về trong buổi chiều ngày đó.
- Các nút trên màn hình chưa có test tự động; phần gọi database phía sau thì có.
