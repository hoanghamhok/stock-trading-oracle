// Chạy thử lớp TradingRepository của màn hình với database thật: đặt, gửi lại, huỷ, và dịch lỗi nghiệp vụ.
using System.Text;
using TradingClient;

Console.OutputEncoding = Encoding.UTF8;
var password = Environment.GetEnvironmentVariable("TRADING_PASSWORD") ?? throw new InvalidOperationException("Thiếu TRADING_PASSWORD");
var repository = new TradingRepository($"User Id=trading;Password={password};Data Source=127.0.0.1:15210/FREEPDB1");
const string account = "TK0010";
var failures = 0;

void Check(string name, bool ok)
{
    Console.WriteLine($"{(ok ? "đạt " : "HỎNG")}  {name}");
    if (!ok) failures++;
}
async Task<decimal> HeldAsync() => Convert.ToDecimal((await repository.AccountAsync(account)).Rows[0]["HELD"]);
async Task<int> ErrorCodeAsync(Func<Task> action)
{
    try { await action(); return 0; }
    catch (TradingException e) { Console.WriteLine($"      {e.Message}"); return e.Code; }
}

var floor = Convert.ToDecimal((await repository.MarketAsync()).Select("SYMBOL = 'SAO'")[0]["FLOOR_PRICE"]);
var before = await HeldAsync();
var reference = Guid.NewGuid().ToString("N");
var id = await repository.PlaceOrderAsync(account, "SAO", "B", "LO", floor, 100, reference);
Check("đặt lệnh mua thì tiền bị phong toả", await HeldAsync() == before + Math.Ceiling(floor * 100 * 1.0015m));
Check("gửi lại cùng mã tham chiếu trả về lệnh cũ", await repository.PlaceOrderAsync(account, "SAO", "B", "LO", floor, 100, reference) == id);
Check("lệnh có trong danh sách hôm nay", (await repository.OrdersAsync(account)).Select($"ORDER_ID = {id}").Length == 1);
await repository.CancelOrderAsync(account, id);
Check("huỷ lệnh thì tiền được trả lại", await HeldAsync() == before);
Check("huỷ lần hai bị từ chối", await ErrorCodeAsync(() => repository.CancelOrderAsync(account, id)) == 20108);
Check("giá ngoài biên độ bị từ chối", await ErrorCodeAsync(() => repository.PlaceOrderAsync(account, "SAO", "B", "LO", floor * 2, 100, Guid.NewGuid().ToString("N"))) == 20103);
Check("tài khoản không tồn tại bị từ chối", await ErrorCodeAsync(() => repository.HoldingsAsync("KHONGCO")) == 20101);
return failures;
