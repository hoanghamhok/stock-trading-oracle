using System.Data;

namespace TradingClient;

public sealed class MainForm : Form
{
    private static readonly Color Buy = Color.FromArgb(0, 128, 80), Sell = Color.FromArgb(196, 43, 28);

    private readonly TradingRepository _repository;
    private readonly ComboBox _account = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 110 };
    private readonly Label _cash = new() { AutoSize = true, Padding = new Padding(12, 6, 0, 0) };
    private readonly DataGridView _market = Grid(), _book = Grid(), _orders = Grid(), _holdings = Grid();
    private readonly TextBox _symbol = new() { ReadOnly = true, Width = 130 };
    private readonly ComboBox _type = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 130 };
    private readonly NumericUpDown _price = new() { Maximum = 10_000_000, Increment = 50, ThousandsSeparator = true, Width = 130 };
    private readonly NumericUpDown _quantity = new() { Maximum = 10_000_000, Minimum = 100, Increment = 100, Value = 100, ThousandsSeparator = true, Width = 130 };
    private readonly Button _buy = new() { Text = "MUA", BackColor = Buy, ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Width = 104, Height = 36 };
    private readonly Button _sell = new() { Text = "BÁN", BackColor = Sell, ForeColor = Color.White, FlatStyle = FlatStyle.Flat, Width = 104, Height = 36 };
    private readonly Button _cancel = new() { Text = "Huỷ lệnh đang chọn", AutoSize = true, Height = 30 };
    private readonly Label _message = new() { Dock = DockStyle.Bottom, Height = 28, Padding = new Padding(8, 6, 0, 0) };
    private readonly System.Windows.Forms.Timer _timer = new() { Interval = 2000 };
    private bool _refreshing;

    public MainForm(TradingRepository repository)
    {
        _repository = repository;
        Text = "Giao dịch chứng khoán";
        Font = new Font("Segoe UI", 9.5f);
        ClientSize = new Size(1360, 760);
        MinimumSize = new Size(1200, 600);
        StartPosition = FormStartPosition.CenterScreen;
        BuildLayout();

        _type.Items.AddRange(["LO", "ATC"]);
        _type.SelectedIndex = 0;
        _type.SelectedIndexChanged += (_, _) => _price.Enabled = _type.Text == "LO";
        _market.SelectionChanged += async (_, _) => await SelectSymbolAsync();
        _account.SelectedIndexChanged += async (_, _) => await RefreshAsync();
        _buy.Click += async (_, _) => await PlaceAsync("B");
        _sell.Click += async (_, _) => await PlaceAsync("S");
        _cancel.Click += async (_, _) => await CancelAsync();
        _timer.Tick += async (_, _) => await RefreshAsync();
    }

    /// <summary>Nạp dữ liệu lần đầu. Tách khỏi sự kiện Shown để chế độ chụp ảnh chờ được đến khi có dữ liệu.</summary>
    public async Task StartAsync()
    {
        await GuardAsync(async () =>
        {
            foreach (DataRow row in (await _repository.AccountsAsync()).Rows) _account.Items.Add(row[0]);
            if (_account.Items.Count > 0) _account.SelectedIndex = 0;
        });
        await RefreshAsync();
        await SelectSymbolAsync();
        _timer.Start();
    }

    private string AccountNo => _account.Text;

    private async Task PlaceAsync(string side)
    {
        // Mã này sinh một lần cho mỗi lần bấm: nếu mất mạng và phải gửi lại thì không thành hai lệnh
        var clientRef = Guid.NewGuid().ToString("N");
        _buy.Enabled = _sell.Enabled = false;
        await GuardAsync(async () =>
        {
            var id = await _repository.PlaceOrderAsync(AccountNo, _symbol.Text, side, _type.Text,
                _type.Text == "LO" ? _price.Value : null, (int)_quantity.Value, clientRef);
            Say($"Đã nhận lệnh {id}: {(side == "B" ? "mua" : "bán")} {_quantity.Value:N0} {_symbol.Text}", Buy);
        });
        _buy.Enabled = _sell.Enabled = true;
        await RefreshAsync();
    }

    private async Task CancelAsync()
    {
        if (_orders.CurrentRow?.DataBoundItem is not DataRowView row) return;
        await GuardAsync(async () =>
        {
            var id = Convert.ToInt64(row["ORDER_ID"]);
            await _repository.CancelOrderAsync(AccountNo, id);
            Say($"Đã huỷ lệnh {id}", Buy);
        });
        await RefreshAsync();
    }

    private async Task SelectSymbolAsync()
    {
        if (_market.CurrentRow?.DataBoundItem is not DataRowView row || (string)row["SYMBOL"] == _symbol.Text) return;
        _symbol.Text = (string)row["SYMBOL"];
        _price.Value = Convert.ToDecimal(row["LAST_PRICE"] is DBNull ? row["REF_PRICE"] : row["LAST_PRICE"]);
        await GuardAsync(async () => Bind(_book, await _repository.OrderBookAsync(_symbol.Text)));
    }

    private async Task RefreshAsync()
    {
        if (_refreshing || AccountNo.Length == 0) return;   // lần trước chưa xong thì bỏ qua nhịp này
        _refreshing = true;
        await GuardAsync(async () =>
        {
            Bind(_market, await _repository.MarketAsync());
            if (_symbol.Text.Length > 0) Bind(_book, await _repository.OrderBookAsync(_symbol.Text));
            Bind(_orders, await _repository.OrdersAsync(AccountNo));
            Bind(_holdings, await _repository.HoldingsAsync(AccountNo));
            var cash = (await _repository.AccountAsync(AccountNo)).Rows[0];
            _cash.Text = $"{cash["FULL_NAME"]}     Khả dụng: {cash["AVAILABLE"]:N0} đ     Phong toả: {cash["HELD"]:N0} đ     Tiền bán chờ về: {cash["PENDING_CASH"]:N0} đ";
        });
        _refreshing = false;
    }

    /// <summary>Lỗi nghiệp vụ hiện ở dòng thông báo. Lỗi kỹ thuật cũng vậy, để đồng hồ làm mới không bật hộp thoại liên tục.</summary>
    private async Task GuardAsync(Func<Task> action)
    {
        try { await action(); }
        catch (TradingException e) { Say(e.Message, Sell); }
        catch (Exception e) { Say("Không kết nối được database: " + e.Message.Split('\n')[0], Sell); }
    }

    private void Say(string text, Color color)
    {
        _message.Text = text;
        _message.ForeColor = color;
    }

    /// <summary>Thay dữ liệu mà không làm mất dòng đang chọn.</summary>
    private static void Bind(DataGridView grid, DataTable table)
    {
        var index = grid.CurrentRow?.Index ?? 0;
        var column = grid.Columns.Cast<DataGridViewColumn>().FirstOrDefault(c => c.Visible);
        grid.DataSource = table;
        if (column is not null && index < grid.Rows.Count) grid.CurrentCell = grid.Rows[index].Cells[column.Index];
    }

    private static DataGridView Grid() => new()
    {
        ColumnHeadersHeight = 28, ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.DisableResizing,
        ColumnHeadersDefaultCellStyle = { WrapMode = DataGridViewTriState.False }, GridColor = Color.Gainsboro,
        Dock = DockStyle.Fill, ReadOnly = true, AutoGenerateColumns = false, AllowUserToAddRows = false, AllowUserToResizeRows = false,
        RowHeadersVisible = false, MultiSelect = false, SelectionMode = DataGridViewSelectionMode.FullRowSelect,
        AutoSizeColumnsMode = DataGridViewAutoSizeColumnsMode.Fill, BackgroundColor = SystemColors.Window, BorderStyle = BorderStyle.None,
    };

    private static void Columns(DataGridView grid, params (string Field, string Title, float Weight)[] columns)
    {
        foreach (var (field, title, weight) in columns)
        {
            var column = new DataGridViewTextBoxColumn { DataPropertyName = field, HeaderText = title, FillWeight = weight, SortMode = DataGridViewColumnSortMode.NotSortable };
            if (field is not ("SYMBOL" or "COMPANY_NAME" or "SIDE" or "ORDER_TYPE" or "STATUS"))
            {
                column.DefaultCellStyle.Format = field == "ENTERED_AT" ? "HH:mm:ss" : field is "ORDER_ID" ? "0" : "N0";
                column.DefaultCellStyle.Alignment = column.HeaderCell.Style.Alignment = DataGridViewContentAlignment.MiddleRight;
            }
            grid.Columns.Add(column);
        }
    }

    private void BuildLayout()
    {
        Columns(_market, ("SYMBOL", "Mã", 50), ("COMPANY_NAME", "Công ty", 145), ("FLOOR_PRICE", "Sàn", 60), ("REF_PRICE", "TC", 60),
            ("CEIL_PRICE", "Trần", 60), ("LAST_PRICE", "Khớp", 60), ("CHANGE", "+/-", 60), ("VOLUME", "KL khớp", 75));
        Columns(_book, ("BID_VOLUME", "KL mua", 100), ("BID_PRICE", "Giá mua", 100), ("ASK_PRICE", "Giá bán", 100), ("ASK_VOLUME", "KL bán", 100));
        Columns(_orders, ("ORDER_ID", "Số lệnh", 70), ("ENTERED_AT", "Giờ", 75), ("SYMBOL", "Mã", 50), ("SIDE", "M/B", 50), ("ORDER_TYPE", "Loại", 50),
            ("PRICE", "Giá", 65), ("QUANTITY", "KL đặt", 65), ("FILLED", "Đã khớp", 75), ("STATUS", "Trạng thái", 90));
        Columns(_holdings, ("SYMBOL", "Mã", 45), ("QUANTITY", "Đang có", 65), ("SELLABLE", "Bán được", 65), ("PENDING", "Chờ về", 60),
            ("PRICE", "Giá", 60), ("MARKET_VALUE", "Giá trị", 95));

        _market.CellFormatting += (_, e) => ColorBy(e, _market, "CHANGE", v => v > 0 ? Buy : v < 0 ? Sell : null);
        _orders.CellFormatting += (_, e) =>
        {
            var field = _orders.Columns[e.ColumnIndex].DataPropertyName;
            if (field == "SIDE" && e.Value is string side) (e.Value, e.CellStyle!.ForeColor) = side == "B" ? ("Mua", Buy) : ("Bán", Sell);
            if (field == "STATUS") e.Value = e.Value switch { "OPEN" => "Chờ khớp", "FILLED" => "Khớp hết", "CANCELLED" => "Đã huỷ", "EXPIRED" => "Hết hạn", var v => v };
        };
        _book.SelectionChanged += (_, _) => _book.ClearSelection();   // sổ lệnh chỉ để xem
        _book.CellFormatting += (_, e) => e.CellStyle!.ForeColor = e.ColumnIndex < 2 ? Buy : Sell;

        var top = new FlowLayoutPanel { Dock = DockStyle.Top, Height = 42, Padding = new Padding(8, 6, 0, 0), WrapContents = false };
        top.Controls.AddRange([new Label { Text = "Tài khoản", AutoSize = true, Padding = new Padding(0, 6, 0, 0) }, _account, _cash]);

        var ticket = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, Padding = new Padding(8) };
        ticket.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 110));
        ticket.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        foreach (var (label, control) in new (string, Control)[] { ("Mã", _symbol), ("Loại lệnh", _type), ("Giá", _price), ("Khối lượng", _quantity) })
        {
            ticket.Controls.Add(new Label { Text = label, AutoSize = true, Padding = new Padding(0, 6, 0, 0) });
            ticket.Controls.Add(control);
        }
        var buttons = new FlowLayoutPanel { AutoSize = true, Margin = new Padding(0, 8, 0, 0) };
        buttons.Controls.AddRange([_buy, _sell]);
        ticket.Controls.Add(buttons);
        ticket.SetColumnSpan(buttons, 2);
        ticket.Controls.Add(new Label());

        var orders = new Panel { Dock = DockStyle.Fill };
        var bar = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 38 };
        bar.Controls.Add(_cancel);
        orders.Controls.AddRange([_orders, bar]);

        var grid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 3, RowCount = 2, Padding = new Padding(4) };
        grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 56));
        grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 44));
        grid.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 260));
        grid.RowStyles.Add(new RowStyle(SizeType.Absolute, 260));
        grid.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
        grid.Controls.Add(Box("Bảng giá", _market), 0, 0);
        grid.Controls.Add(Box("Sổ lệnh", _book), 1, 0);
        grid.Controls.Add(Box("Đặt lệnh", ticket), 2, 0);
        grid.Controls.Add(Box("Lệnh hôm nay", orders), 0, 1);
        var holdings = Box("Danh mục", _holdings);
        grid.Controls.Add(holdings, 1, 1);
        grid.SetColumnSpan(holdings, 2);

        Controls.AddRange([grid, top, _message]);
    }

    private static void ColorBy(DataGridViewCellFormattingEventArgs e, DataGridView grid, string field, Func<decimal, Color?> pick)
    {
        if (grid.Columns[e.ColumnIndex].DataPropertyName is not ("CHANGE" or "LAST_PRICE")) return;
        if (grid.Rows[e.RowIndex].DataBoundItem is DataRowView row && row[field] is not DBNull && pick(Convert.ToDecimal(row[field])) is { } color)
            e.CellStyle!.ForeColor = color;
    }

    private static GroupBox Box(string title, Control content)
    {
        var box = new GroupBox { Text = title, Dock = DockStyle.Fill, Padding = new Padding(6) };
        box.Controls.Add(content);
        return box;
    }
}
