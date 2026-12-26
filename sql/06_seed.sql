-- Mã và công ty hư cấu. Giá chỉ để chạy thử.
insert into stock (symbol, company_name) values ('SAO', 'CTCP Sao Mai Thép');
insert into stock (symbol, company_name) values ('BIE', 'Ngân hàng Biển Xanh');
insert into stock (symbol, company_name) values ('LUA', 'CTCP Lúa Vàng');
insert into stock (symbol, company_name) values ('DEN', 'CTCP Điện Đêm');
insert into market_clock (trade_date, phase) values (date '2026-12-25', 'CLOSED');
insert into stock_price values (date '2026-12-25', 'SAO', 27000, 28850, 25150, 27000);
insert into stock_price values (date '2026-12-25', 'BIE', 92000, 98400, 85600, 92000);
insert into stock_price values (date '2026-12-25', 'LUA', 65000, 69500, 60500, 65000);
insert into stock_price values (date '2026-12-25', 'DEN', 8500, 9090, 7910, 8500);
declare
    v_id number;
begin
    for i in 1 .. 10 loop
        pkg_core.open_account('TK' || to_char(i, 'FM0000'), 'Khách hàng ' || to_char(i, 'FM00'), v_id);
        pkg_core.deposit_cash('TK' || to_char(i, 'FM0000'), 2000000000);
        for s in (select symbol from stock) loop
            pkg_core.deposit_stock('TK' || to_char(i, 'FM0000'), s.symbol, 20000);
        end loop;
    end loop;
end;
/
commit;
