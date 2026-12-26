using System.Globalization;

namespace TradingClient;

internal static class Program
{
    /// <summary>
    /// Đọc mật khẩu từ biến môi trường TRADING_PASSWORD hoặc file .env của project.
    /// Thêm "--screenshot duong-dan.png" để chụp màn hình rồi thoát, dùng cho tài liệu và kiểm tra nhanh.
    /// </summary>
    [STAThread]
    private static void Main(string[] args)
    {
        CultureInfo.DefaultThreadCurrentCulture = CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("vi-VN");
        ApplicationConfiguration.Initialize();
        var password = Environment.GetEnvironmentVariable("TRADING_PASSWORD") ?? FromEnvFile();
        if (password is null)
        {
            MessageBox.Show("Chưa có mật khẩu. Chạy \"python run.py up\" trước, hoặc đặt biến môi trường TRADING_PASSWORD.");
            return;
        }
        var form = new MainForm(new TradingRepository($"User Id=trading;Password={password};Data Source=127.0.0.1:15210/FREEPDB1;Connection Timeout=5"));
        form.Shown += async (_, _) =>
        {
            await form.StartAsync();
            if (args is not ["--screenshot", var path]) return;
            await Task.Delay(500);
            using var image = new Bitmap(form.Width, form.Height);
            form.DrawToBitmap(image, new Rectangle(Point.Empty, form.Size));
            image.Save(path);
            form.Close();
        };
        Application.Run(form);
    }

    private static string? FromEnvFile()
    {
        for (var folder = new DirectoryInfo(AppContext.BaseDirectory); folder is not null; folder = folder.Parent)
        {
            var file = Path.Combine(folder.FullName, ".env");
            if (File.Exists(file))
                return File.ReadLines(file).FirstOrDefault(l => l.StartsWith("TRADING_PASSWORD="))?["TRADING_PASSWORD=".Length..].Trim();
        }
        return null;
    }
}
