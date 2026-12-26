using System.Data;
using Oracle.ManagedDataAccess.Client;
using Oracle.ManagedDataAccess.Types;

namespace TradingClient;

/// <summary>Lỗi nghiệp vụ do PL/SQL trả về (ORA-20101 đến ORA-20110). Câu chữ hiển thị được cho người dùng.</summary>
public sealed class TradingException(int code, string message) : Exception(message)
{
    public int Code { get; } = code;
}

/// <summary>Cửa duy nhất xuống database. Màn hình không chứa SQL, và mọi giá trị đều đi qua tham số.</summary>
public sealed class TradingRepository(string connectionString)
{
    public Task<DataTable> MarketAsync() => QueryAsync("pkg_query.market");
    public Task<DataTable> OrderBookAsync(string symbol) => QueryAsync("pkg_query.order_book", symbol);
    public Task<DataTable> AccountAsync(string accountNo) => QueryAsync("pkg_query.account_summary", accountNo);
    public Task<DataTable> HoldingsAsync(string accountNo) => QueryAsync("pkg_query.holdings", accountNo);
    public Task<DataTable> OrdersAsync(string accountNo) => QueryAsync("pkg_query.orders_today", accountNo);

    public async Task<DataTable> AccountsAsync()
    {
        await using var connection = await OpenAsync();
        await using var command = new OracleCommand("select account_no from account where status = 'ACTIVE' order by account_no", connection);
        var table = new DataTable();
        table.Load(await command.ExecuteReaderAsync());
        return table;
    }

    /// <param name="clientRef">Sinh một lần cho mỗi lần bấm nút. Gửi lại cùng mã này không tạo lệnh thứ hai.</param>
    public Task<long> PlaceOrderAsync(string accountNo, string symbol, string side, string orderType, decimal? price, int quantity, string clientRef) =>
        InTransactionAsync(async command =>
        {
            command.CommandText = "pkg_trading.place_order";
            command.Parameters.Add("p_account_no", OracleDbType.Varchar2, accountNo, ParameterDirection.Input);
            command.Parameters.Add("p_symbol", OracleDbType.Varchar2, symbol, ParameterDirection.Input);
            command.Parameters.Add("p_side", OracleDbType.Varchar2, side, ParameterDirection.Input);
            command.Parameters.Add("p_order_type", OracleDbType.Varchar2, orderType, ParameterDirection.Input);
            command.Parameters.Add("p_price", OracleDbType.Decimal, price, ParameterDirection.Input);
            command.Parameters.Add("p_quantity", OracleDbType.Int32, quantity, ParameterDirection.Input);
            command.Parameters.Add("p_client_ref", OracleDbType.Varchar2, clientRef, ParameterDirection.Input);
            var orderId = command.Parameters.Add("o_order_id", OracleDbType.Int64, ParameterDirection.Output);
            await command.ExecuteNonQueryAsync();
            return ((OracleDecimal)orderId.Value).ToInt64();
        });

    public Task CancelOrderAsync(string accountNo, long orderId) =>
        InTransactionAsync(async command =>
        {
            command.CommandText = "pkg_trading.cancel_order";
            command.Parameters.Add("p_account_no", OracleDbType.Varchar2, accountNo, ParameterDirection.Input);
            command.Parameters.Add("p_order_id", OracleDbType.Int64, orderId, ParameterDirection.Input);
            return await command.ExecuteNonQueryAsync();
        });

    private async Task<OracleConnection> OpenAsync()
    {
        var connection = new OracleConnection(connectionString);
        await connection.OpenAsync();
        return connection;
    }

    private async Task<T> InTransactionAsync<T>(Func<OracleCommand, Task<T>> work)
    {
        await using var connection = await OpenAsync();
        await using var transaction = (OracleTransaction)await connection.BeginTransactionAsync();
        await using var command = connection.CreateCommand();
        command.CommandType = CommandType.StoredProcedure;
        command.BindByName = true;
        try
        {
            var result = await work(command);
            await transaction.CommitAsync();
            return result;
        }
        catch (OracleException e)
        {
            await transaction.RollbackAsync();
            throw Translate(e);
        }
    }

    private async Task<DataTable> QueryAsync(string procedure, string? argument = null)
    {
        await using var connection = await OpenAsync();
        await using var command = connection.CreateCommand();
        command.CommandType = CommandType.StoredProcedure;
        command.CommandText = procedure;
        if (argument is not null) command.Parameters.Add("p", OracleDbType.Varchar2, argument, ParameterDirection.Input);
        command.Parameters.Add("o_rows", OracleDbType.RefCursor, ParameterDirection.Output);
        var table = new DataTable();
        try
        {
            table.Load(await command.ExecuteReaderAsync());
        }
        catch (OracleException e)
        {
            throw Translate(e);
        }
        return table;
    }

    /// <summary>Giữ dòng đầu của lỗi nghiệp vụ, bỏ phần "ORA-20106:" và ngăn xếp lời gọi phía sau.</summary>
    private static Exception Translate(OracleException e) =>
        e.Number is >= 20101 and <= 20110
            ? new TradingException(e.Number, e.Message.Split('\n')[0].Split(": ", 2)[^1].Trim())
            : e;
}
