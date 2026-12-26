/* Thứ tự khoá, áp dụng cho mọi thủ tục trong hệ thống:
     1. mã chứng khoán (dòng trong bảng stock)
     2. các tài khoản liên quan, theo account_id tăng dần
   Không ai chờ khoá mã khi đang giữ khoá tài khoản, và mọi phiên khoá tài khoản theo cùng một chiều,
   nên không thể có vòng chờ lẫn nhau. Các thủ tục không tự commit: bên gọi quyết định. */
create or replace package pkg_trading as
    procedure place_order(p_account_no varchar2, p_symbol varchar2, p_side varchar2, p_order_type varchar2,
                          p_price number, p_quantity number, p_client_ref varchar2, o_order_id out number);
    procedure cancel_order(p_account_no varchar2, p_order_id number);
    procedure run_auction(p_symbol varchar2, o_price out number, o_volume out number);
    procedure release_order(p_order orders%rowtype, p_status varchar2);   -- dùng cho huỷ lệnh và hết ngày
end pkg_trading;
/
create or replace package body pkg_trading as

    procedure lock_symbol(p_symbol varchar2) is
        v_status stock.status%type;
    begin
        select status into v_status from stock where symbol = p_symbol for update;
        if v_status <> 'ACTIVE' then
            raise_application_error(pkg_core.e_symbol, 'Mã ' || p_symbol || ' đang tạm ngừng giao dịch');
        end if;
    exception
        when no_data_found then
            raise_application_error(pkg_core.e_symbol, 'Không có mã ' || p_symbol);
    end;

    -- Tiền phải phong toả cho một lệnh mua còn p_quantity cổ phiếu, làm tròn lên
    function buy_hold(p_price number, p_quantity number) return number is
    begin
        return ceil(p_price * p_quantity * (1 + pkg_core.param('BUY_FEE')));
    end;

    /* Ghi nhận một lần khớp. Hai tài khoản đã được khoá từ trước.
       Phí làm tròn xuống, còn tiền phong toả làm tròn lên, nên phần phong toả được giải ra luôn đủ trả. */
    procedure execute_trade(p_buy_id number, p_sell_id number, p_price number, p_quantity number) is
        v_buy    orders%rowtype;
        v_sell   orders%rowtype;
        v_value  number := p_price * p_quantity;
        v_bfee   number := trunc(v_value * pkg_core.param('BUY_FEE'));
        v_sfee   number := trunc(v_value * pkg_core.param('SELL_FEE'));
        v_tax    number := trunc(v_value * pkg_core.param('SELL_TAX'));
        v_day    date := pkg_core.trade_date;
        v_settle date := pkg_core.add_business_days(v_day, pkg_core.param('SETTLE_DAYS'));
        v_hold   number;
        v_trade  number;
    begin
        select * into v_buy  from orders where order_id = p_buy_id;
        select * into v_sell from orders where order_id = p_sell_id;

        insert into trade (trade_date, symbol, buy_order_id, sell_order_id, price, quantity, buy_fee, sell_fee, sell_tax)
        values (v_day, v_buy.symbol, p_buy_id, p_sell_id, p_price, p_quantity, v_bfee, v_sfee, v_tax)
        returning trade_id into v_trade;

        -- bên mua: giải phong toả phần vừa khớp, trả tiền ngay, chứng khoán về sau
        v_hold := buy_hold(v_buy.price, v_buy.quantity - v_buy.filled - p_quantity);
        update cash_account set held = held - (v_buy.hold_amount - v_hold) where account_id = v_buy.account_id;
        pkg_core.move_cash(v_buy.account_id, -(v_value + v_bfee), 'BUY', v_trade);
        update orders set filled = filled + p_quantity, hold_amount = v_hold,
                          status = case when filled + p_quantity = quantity then 'FILLED' else 'OPEN' end
        where order_id = p_buy_id;

        -- bên bán: giao chứng khoán ngay, tiền về sau
        update holding set held = held - p_quantity where account_id = v_sell.account_id and symbol = v_sell.symbol;
        pkg_core.move_stock(v_sell.account_id, v_sell.symbol, -p_quantity, 'SELL', v_trade);
        update orders set filled = filled + p_quantity,
                          status = case when filled + p_quantity = quantity then 'FILLED' else 'OPEN' end
        where order_id = p_sell_id;

        insert into settlement (trade_id, account_id, kind, symbol, amount, settle_date)
        values (v_trade, v_buy.account_id, 'STOCK', v_buy.symbol, p_quantity, v_settle);
        insert into settlement (trade_id, account_id, kind, symbol, amount, settle_date)
        values (v_trade, v_sell.account_id, 'CASH', v_sell.symbol, v_value - v_sfee - v_tax, v_settle);
    end;

    procedure validate(p_symbol varchar2, p_side varchar2, p_order_type varchar2, p_price number, p_quantity number, o_price out number) is
        v_phase market_clock.phase%type := pkg_core.phase;
        v_band  stock_price%rowtype;
    begin
        if p_side is null or p_side not in ('B', 'S') then
            raise_application_error(pkg_core.e_input, 'Chiều lệnh phải là B hoặc S');
        end if;
        if p_order_type = 'LO' and v_phase <> 'OPEN' then
            raise_application_error(pkg_core.e_phase, 'Lệnh LO chỉ nhận trong phiên liên tục');
        elsif p_order_type = 'ATC' and v_phase <> 'ATC' then
            raise_application_error(pkg_core.e_phase, 'Lệnh ATC chỉ nhận trong phiên đóng cửa');
        elsif p_order_type is null or p_order_type not in ('LO', 'ATC') then
            raise_application_error(pkg_core.e_input, 'Loại lệnh phải là LO hoặc ATC');
        end if;
        if p_quantity is null or p_quantity <= 0 or mod(p_quantity, pkg_core.param('LOT_SIZE')) <> 0 then
            raise_application_error(pkg_core.e_lot, 'Khối lượng phải là bội số của ' || pkg_core.param('LOT_SIZE'));
        end if;

        begin
            select * into v_band from stock_price where symbol = p_symbol and trade_date = pkg_core.trade_date;
        exception
            when no_data_found then
                raise_application_error(pkg_core.e_symbol, 'Mã ' || p_symbol || ' chưa có giá tham chiếu hôm nay');
        end;
        if p_order_type = 'ATC' then
            o_price := case p_side when 'B' then v_band.ceil_price else v_band.floor_price end;
            return;
        end if;
        if p_price is null or p_price not between v_band.floor_price and v_band.ceil_price then
            raise_application_error(pkg_core.e_price, 'Giá phải từ ' || v_band.floor_price || ' đến ' || v_band.ceil_price);
        end if;
        if mod(p_price, pkg_core.tick_size(p_price)) <> 0 then
            raise_application_error(pkg_core.e_price, 'Giá phải là bội số của ' || pkg_core.tick_size(p_price));
        end if;
        o_price := p_price;
    end;

    procedure place_order(p_account_no varchar2, p_symbol varchar2, p_side varchar2, p_order_type varchar2,
                          p_price number, p_quantity number, p_client_ref varchar2, o_order_id out number) is
        cursor c_match(cp_price number) is
            /* Các lệnh đối ứng sẽ khớp, theo ưu tiên giá rồi thời gian. prior_qty: tổng khối lượng đứng trước lệnh đó. */
            select order_id, account_id, price, least(remaining, p_quantity - prior_qty) as quantity
            from (select o.order_id, o.account_id, o.price, o.quantity - o.filled as remaining,
                         nvl(sum(o.quantity - o.filled) over (
                                 order by case p_side when 'B' then o.price else -o.price end, o.order_id
                                 rows between unbounded preceding and 1 preceding), 0) as prior_qty
                  from orders o
                  where o.open_symbol = p_symbol
                    and o.open_side = case p_side when 'B' then 'S' else 'B' end
                    and ((p_side = 'B' and o.open_price <= cp_price) or (p_side = 'S' and o.open_price >= cp_price)))
            where prior_qty < p_quantity
            order by prior_qty;
        type t_matches is table of c_match%rowtype;
        v_matches  t_matches := t_matches();
        -- Mảng đánh chỉ số theo account_id: tự loại trùng và luôn duyệt theo thứ tự tăng dần
        type t_account_set is table of boolean index by pls_integer;
        v_accounts t_account_set;
        v_id       pls_integer;
        v_account  number := pkg_core.account_id_of(p_account_no);
        v_price    number;
        v_hold     number := 0;
        v_avail    number;
    begin
        if p_client_ref is null then
            raise_application_error(pkg_core.e_input, 'Thiếu mã tham chiếu của client');
        end if;
        lock_symbol(p_symbol);
        -- Kiểm tra sau khi khoá: phiên giao dịch có thể vừa đổi trong lúc chờ
        validate(p_symbol, p_side, p_order_type, p_price, p_quantity, v_price);

        -- Client gửi lại cùng một lệnh (ví dụ mất mạng): trả về lệnh cũ, không đặt lần hai
        begin
            select order_id into o_order_id from orders where client_ref = p_client_ref and account_id = v_account;
            return;
        exception
            when no_data_found then null;
        end;

        if p_order_type = 'LO' then
            open c_match(v_price);
            fetch c_match bulk collect into v_matches;
            close c_match;
        end if;

        for i in 1 .. v_matches.count loop
            if v_matches(i).account_id = v_account then
                raise_application_error(pkg_core.e_self, 'Lệnh sẽ khớp với chính lệnh đang chờ của tài khoản');
            end if;
            v_accounts(v_matches(i).account_id) := true;
        end loop;
        v_accounts(v_account) := true;

        -- Khoá tài khoản theo thứ tự tăng dần, xem ghi chú đầu file
        v_id := v_accounts.first;
        while v_id is not null loop
            pkg_core.lock_account(v_id);
            v_id := v_accounts.next(v_id);
        end loop;

        if p_side = 'B' then
            v_hold := buy_hold(v_price, p_quantity);
            select balance - held into v_avail from cash_account where account_id = v_account;
            if v_avail < v_hold then
                raise_application_error(pkg_core.e_cash, 'Không đủ tiền: cần ' || v_hold || ', còn ' || v_avail);
            end if;
            update cash_account set held = held + v_hold where account_id = v_account;
        else
            select nvl(max(quantity - held), 0) into v_avail from holding where account_id = v_account and symbol = p_symbol;
            if v_avail < p_quantity then
                raise_application_error(pkg_core.e_stock, 'Không đủ cổ phiếu ' || p_symbol || ': cần ' || p_quantity || ', còn ' || v_avail);
            end if;
            update holding set held = held + p_quantity where account_id = v_account and symbol = p_symbol;
        end if;

        insert into orders (client_ref, account_id, symbol, trade_date, side, order_type, price, quantity, hold_amount)
        values (p_client_ref, v_account, p_symbol, pkg_core.trade_date, p_side, p_order_type, v_price, p_quantity, v_hold)
        returning order_id into o_order_id;

        for i in 1 .. v_matches.count loop   -- giá khớp là giá của lệnh đến trước
            if p_side = 'B' then
                execute_trade(o_order_id, v_matches(i).order_id, v_matches(i).price, v_matches(i).quantity);
            else
                execute_trade(v_matches(i).order_id, o_order_id, v_matches(i).price, v_matches(i).quantity);
            end if;
        end loop;
    end;

    procedure release_order(p_order orders%rowtype, p_status varchar2) is
    begin
        if p_order.side = 'B' then
            update cash_account set held = held - p_order.hold_amount where account_id = p_order.account_id;
        else
            update holding set held = held - (p_order.quantity - p_order.filled)
            where account_id = p_order.account_id and symbol = p_order.symbol;
        end if;
        update orders set status = p_status, hold_amount = 0 where order_id = p_order.order_id;
    end;

    procedure cancel_order(p_account_no varchar2, p_order_id number) is
        v_account number := pkg_core.account_id_of(p_account_no);
        v_order   orders%rowtype;
    begin
        begin
            select * into v_order from orders where order_id = p_order_id and account_id = v_account;
        exception
            when no_data_found then
                raise_application_error(pkg_core.e_order, 'Tài khoản không có lệnh ' || p_order_id);
        end;
        lock_symbol(v_order.symbol);
        pkg_core.lock_account(v_account);
        -- Kiểm tra sau khi khoá: trong lúc chờ, phiên có thể đã đổi và lệnh có thể đã khớp
        if pkg_core.phase <> 'OPEN' then
            raise_application_error(pkg_core.e_phase, 'Chỉ huỷ được lệnh trong phiên liên tục');
        end if;
        select * into v_order from orders where order_id = p_order_id;
        if v_order.status <> 'OPEN' then
            raise_application_error(pkg_core.e_order, 'Lệnh ' || p_order_id || ' không còn chờ khớp');
        end if;
        release_order(v_order, 'CANCELLED');
    end;

    /* Khớp lệnh định kỳ: chọn một giá duy nhất cho khối lượng khớp lớn nhất.
       Nếu nhiều giá bằng nhau: lấy giá có chênh lệch mua bán nhỏ nhất, rồi gần giá tham chiếu nhất. */
    procedure run_auction(p_symbol varchar2, o_price out number, o_volume out number) is
    begin
        lock_symbol(p_symbol);
        o_volume := 0;
        begin
            with book as (
                select side, price, quantity - filled as remaining from orders where open_symbol = p_symbol
            ), candidate as (
                select price from book
                union
                select ref_price from stock_price where symbol = p_symbol and trade_date = pkg_core.trade_date
            ), volume as (
                select c.price,
                       nvl(sum(case when b.side = 'B' and b.price >= c.price then b.remaining end), 0) as demand,
                       nvl(sum(case when b.side = 'S' and b.price <= c.price then b.remaining end), 0) as supply
                from candidate c cross join book b
                group by c.price
            )
            select v.price, least(v.demand, v.supply) into o_price, o_volume
            from volume v join stock_price p on p.symbol = p_symbol and p.trade_date = pkg_core.trade_date
            order by least(v.demand, v.supply) desc, abs(v.demand - v.supply), abs(v.price - p.ref_price), v.price
            fetch first 1 row only;
        exception
            when no_data_found then null;
        end;
        if o_volume = 0 then
            o_price := null;
            return;
        end if;

        for a in (select distinct account_id from orders where open_symbol = p_symbol order by account_id) loop
            pkg_core.lock_account(a.account_id);
        end loop;

        /* Xếp mỗi bên thành một hàng: lệnh ATC trước, rồi giá tốt, rồi thời gian. Mỗi lệnh chiếm một đoạn (q_from, q_to].
           Đoạn mua và đoạn bán giao nhau bao nhiêu thì hai lệnh đó khớp bấy nhiêu. */
        for m in (
            with queue as (
                select order_id, account_id, side, q_to - remaining as q_from, least(q_to, o_volume) as q_to
                from (select o.order_id, o.account_id, o.side, o.quantity - o.filled as remaining,
                             sum(o.quantity - o.filled) over (partition by o.side
                                 order by case o.order_type when 'ATC' then 0 else 1 end,
                                          case o.side when 'B' then -o.price else o.price end, o.order_id
                                 rows unbounded preceding) as q_to
                      from orders o
                      where o.open_symbol = p_symbol
                        and ((o.side = 'B' and o.price >= o_price) or (o.side = 'S' and o.price <= o_price)))
                where q_to - remaining < o_volume
            )
            select b.order_id as buy_id, s.order_id as sell_id, least(b.q_to, s.q_to) - greatest(b.q_from, s.q_from) as quantity
            from queue b join queue s on s.side = 'S' and s.q_from < b.q_to and s.q_to > b.q_from
            where b.side = 'B'
            order by greatest(b.q_from, s.q_from)
        ) loop
            execute_trade(m.buy_id, m.sell_id, o_price, m.quantity);
        end loop;
    end;
end pkg_trading;
/
