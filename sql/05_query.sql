create or replace view v_order_book as
select open_symbol as symbol, side, price, sum(quantity - filled) as volume, count(*) as order_count
from orders where open_symbol is not null
group by open_symbol, side, price;

/* Phải luôn rỗng. Mỗi dòng là một chỗ sổ sách không khớp nhau. */
create or replace view v_integrity_issue as
select 'CASH_HELD' as rule, to_char(c.account_id) as ref, c.held as actual, nvl(o.hold, 0) as expected
from cash_account c left join (select account_id, sum(hold_amount) as hold from orders where status = 'OPEN' group by account_id) o
     on o.account_id = c.account_id
where c.held <> nvl(o.hold, 0)
union all
select 'STOCK_HELD', h.account_id || '/' || h.symbol, h.held, nvl(o.qty, 0)
from holding h left join (select account_id, symbol, sum(quantity - filled) as qty from orders where status = 'OPEN' and side = 'S'
                          group by account_id, symbol) o on o.account_id = h.account_id and o.symbol = h.symbol
where h.held <> nvl(o.qty, 0)
union all
select 'CASH_LEDGER', to_char(c.account_id), c.balance, nvl(l.amount, 0)
from cash_account c left join (select account_id, sum(amount) as amount from cash_ledger group by account_id) l on l.account_id = c.account_id
where c.balance <> nvl(l.amount, 0)
union all
select 'STOCK_LEDGER', h.account_id || '/' || h.symbol, h.quantity, nvl(l.qty, 0)
from holding h left join (select account_id, symbol, sum(quantity) as qty from stock_ledger group by account_id, symbol) l
     on l.account_id = h.account_id and l.symbol = h.symbol
where h.quantity <> nvl(l.qty, 0)
union all   -- tiền không tự sinh ra hay mất đi: tiền nộp vào = số dư + đang chờ về + phí và thuế đã thu
select 'CASH_CONSERVED', 'ALL', a.v, b.v
from (select (select nvl(sum(balance), 0) from cash_account) + (select nvl(sum(amount), 0) from settlement where kind = 'CASH' and status = 'PENDING')
           + (select nvl(sum(buy_fee + sell_fee + sell_tax), 0) from trade) as v from dual) a,
     (select nvl(sum(amount), 0) as v from cash_ledger where reason = 'DEPOSIT') b
where a.v <> b.v
union all   -- số cổ phiếu mỗi mã: lưu ký vào = đang có + đang chờ về
select 'STOCK_CONSERVED', s.symbol, nvl(h.qty, 0) + nvl(p.qty, 0), nvl(d.qty, 0)
from stock s
left join (select symbol, sum(quantity) as qty from holding group by symbol) h on h.symbol = s.symbol
left join (select symbol, sum(amount) as qty from settlement where kind = 'STOCK' and status = 'PENDING' group by symbol) p on p.symbol = s.symbol
left join (select symbol, sum(quantity) as qty from stock_ledger where reason = 'DEPOSIT' group by symbol) d on d.symbol = s.symbol
where nvl(h.qty, 0) + nvl(p.qty, 0) <> nvl(d.qty, 0)
union all
select 'ORDER_FILLED', to_char(o.order_id), o.filled, nvl(t.qty, 0)
from orders o left join (select order_id, sum(quantity) as qty from (select buy_order_id as order_id, quantity from trade
                         union all select sell_order_id, quantity from trade) group by order_id) t on t.order_id = o.order_id
where o.filled <> nvl(t.qty, 0);

create or replace package pkg_query as
    procedure market(o_rows out sys_refcursor);
    procedure order_book(p_symbol varchar2, o_rows out sys_refcursor);
    procedure account_summary(p_account_no varchar2, o_rows out sys_refcursor);
    procedure holdings(p_account_no varchar2, o_rows out sys_refcursor);
    procedure orders_today(p_account_no varchar2, o_rows out sys_refcursor);
end pkg_query;
/
create or replace package body pkg_query as

    procedure market(o_rows out sys_refcursor) is
    begin
        open o_rows for
            select p.symbol, s.company_name, p.floor_price, p.ref_price, p.ceil_price, t.last_price,
                   t.last_price - p.ref_price as change, nvl(t.volume, 0) as volume
            from market_clock c
            join stock_price p on p.trade_date = c.trade_date
            join stock s on s.symbol = p.symbol
            left join (select symbol, trade_date, sum(quantity) as volume,
                              max(price) keep (dense_rank last order by trade_id) as last_price
                       from trade group by symbol, trade_date) t on t.symbol = p.symbol and t.trade_date = p.trade_date
            order by p.symbol;
    end;

    -- Ba mức giá tốt nhất mỗi bên, xếp cạnh nhau như bảng giá
    procedure order_book(p_symbol varchar2, o_rows out sys_refcursor) is
    begin
        open o_rows for
            with ranked as (
                select side, price, volume,
                       row_number() over (partition by side order by case side when 'B' then -price else price end) as lvl
                from v_order_book where symbol = p_symbol
            )
            select n.lvl, b.volume as bid_volume, b.price as bid_price, s.price as ask_price, s.volume as ask_volume
            from (select level as lvl from dual connect by level <= 3) n
            left join ranked b on b.side = 'B' and b.lvl = n.lvl
            left join ranked s on s.side = 'S' and s.lvl = n.lvl
            order by n.lvl;
    end;

    procedure account_summary(p_account_no varchar2, o_rows out sys_refcursor) is
        v_id number := pkg_core.account_id_of(p_account_no);
    begin
        open o_rows for
            select a.account_no, a.full_name, c.balance, c.held, c.balance - c.held as available,
                   (select nvl(sum(amount), 0) from settlement s where s.account_id = v_id and s.status = 'PENDING' and s.kind = 'CASH') as pending_cash
            from account a join cash_account c on c.account_id = a.account_id
            where a.account_id = v_id;
    end;

    procedure holdings(p_account_no varchar2, o_rows out sys_refcursor) is
        v_id number := pkg_core.account_id_of(p_account_no);
    begin
        open o_rows for
            with owned as (
                select symbol, quantity, held, 0 as pending from holding where account_id = v_id
                union all
                select symbol, 0, 0, amount from settlement where account_id = v_id and status = 'PENDING' and kind = 'STOCK'
            )
            select o.symbol, sum(o.quantity) as quantity, sum(o.quantity - o.held) as sellable, sum(o.pending) as pending,
                   max(p.price) as price, (sum(o.quantity) + sum(o.pending)) * max(p.price) as market_value
            from owned o
            join (select p.symbol, nvl(max(t.price) keep (dense_rank last order by t.trade_id nulls first), max(p.ref_price)) as price
                  from market_clock c join stock_price p on p.trade_date = c.trade_date
                  left join trade t on t.symbol = p.symbol and t.trade_date = p.trade_date
                  group by p.symbol) p on p.symbol = o.symbol
            group by o.symbol
            having sum(o.quantity) + sum(o.pending) > 0
            order by o.symbol;
    end;

    procedure orders_today(p_account_no varchar2, o_rows out sys_refcursor) is
        v_id number := pkg_core.account_id_of(p_account_no);
    begin
        open o_rows for
            select order_id, symbol, side, order_type, price, quantity, filled, status, entered_at
            from orders where account_id = v_id and trade_date = pkg_core.trade_date
            order by order_id desc;
    end;
end pkg_query;
/
