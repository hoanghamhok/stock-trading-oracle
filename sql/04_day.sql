create or replace package pkg_day as
    procedure open_day(p_date date);      -- thanh toán các khoản đến hạn, tạo giá tham chiếu, mở phiên
    procedure start_atc;
    procedure close_day;                  -- khớp định kỳ mọi mã, hết hạn lệnh còn chờ, chốt giá đóng cửa
end pkg_day;
/
create or replace package body pkg_day as

    procedure set_phase(p_from varchar2, p_to varchar2) is
        v market_clock.phase%type;
    begin
        select phase into v from market_clock for update;
        if v <> p_from then
            raise_application_error(pkg_core.e_phase, 'Thị trường đang ở trạng thái ' || v || ', không phải ' || p_from);
        end if;
        update market_clock set phase = p_to;
    end;

    -- Khoá mọi mã để chắc chắn không còn lệnh nào đang đặt dở khi đổi phiên
    procedure lock_all_symbols is
    begin
        for s in (select symbol from stock order by symbol) loop
            for x in (select symbol from stock where symbol = s.symbol for update) loop null; end loop;
        end loop;
    end;

    procedure settle_due(p_date date) is
        v_account number := -1;
    begin
        for s in (select * from settlement where status = 'PENDING' and settle_date <= p_date order by account_id, settlement_id) loop
            if s.account_id <> v_account then
                pkg_core.lock_account(s.account_id);
                v_account := s.account_id;
            end if;
            if s.kind = 'CASH' then
                pkg_core.move_cash(s.account_id, s.amount, 'SETTLE', s.trade_id);
            else
                pkg_core.move_stock(s.account_id, s.symbol, s.amount, 'SETTLE', s.trade_id);
            end if;
            update settlement set status = 'DONE' where settlement_id = s.settlement_id;
        end loop;
    end;

    procedure open_day(p_date date) is
        v_day  date := trunc(p_date);
        v_band number := pkg_core.param('PRICE_BAND');
    begin
        if v_day <= pkg_core.trade_date then
            raise_application_error(pkg_core.e_phase, 'Ngày mở phiên phải sau ngày ' || to_char(pkg_core.trade_date, 'DD/MM/YYYY'));
        end if;
        if not pkg_core.is_business_day(v_day) then
            raise_application_error(pkg_core.e_phase, to_char(v_day, 'DD/MM/YYYY') || ' không phải ngày giao dịch');
        end if;
        set_phase('CLOSED', 'OPEN');
        update market_clock set trade_date = v_day;
        settle_due(v_day);

        -- Giá tham chiếu là giá đóng cửa gần nhất. Giá trần làm tròn xuống, giá sàn làm tròn lên theo bước giá.
        insert into stock_price (trade_date, symbol, ref_price, ceil_price, floor_price)
        select v_day, symbol, ref, trunc(hi / pkg_core.tick_size(hi)) * pkg_core.tick_size(hi),
               ceil(lo / pkg_core.tick_size(lo)) * pkg_core.tick_size(lo)
        from (select symbol, ref, ref * (1 + v_band) as hi, ref * (1 - v_band) as lo
              from (select symbol, max(nvl(close_price, ref_price)) keep (dense_rank last order by trade_date) as ref
                    from stock_price group by symbol));
    end;

    procedure start_atc is
    begin
        lock_all_symbols;
        set_phase('OPEN', 'ATC');
    end;

    procedure close_day is
        v_price number;
        v_vol   number;
        v_day   date := pkg_core.trade_date;
    begin
        lock_all_symbols;
        set_phase('ATC', 'CLOSED');
        for s in (select symbol from stock where status = 'ACTIVE' order by symbol) loop
            pkg_trading.run_auction(s.symbol, v_price, v_vol);
        end loop;

        for o in (select * from orders where open_symbol is not null order by account_id, order_id) loop
            pkg_core.lock_account(o.account_id);
            pkg_trading.release_order(o, 'EXPIRED');
        end loop;

        update stock_price p set close_price = nvl(
            (select max(t.price) keep (dense_rank last order by t.trade_id) from trade t
             where t.symbol = p.symbol and t.trade_date = v_day), p.ref_price)
        where p.trade_date = v_day;
    exception
        when others then
            -- Bước này thường chạy tự động cuối ngày. Ghi lại lỗi kèm dòng code gây lỗi, rồi vẫn báo lỗi cho bên gọi.
            pkg_core.log_error('pkg_day.close_day', sqlerrm, dbms_utility.format_error_backtrace);
            raise;
    end;
end pkg_day;
/
