-- Bản LỖI: kiểm tra số dư trước rồi mới trừ, không khoá. Hai phiên cùng đọc thấy "còn đủ" và cùng được nhận.
create or replace procedure bug_sell_no_lock(p_account_id number, p_symbol varchar2, p_quantity number, p_pause number) as
    v_avail number;
begin
    select quantity - held into v_avail from holding where account_id = p_account_id and symbol = p_symbol;
    if v_avail < p_quantity then
        raise_application_error(-20107, 'Không đủ cổ phiếu');
    end if;
    dbms_session.sleep(p_pause);    -- thay cho thời gian xử lý, để lỗi dễ lặp lại
    insert into bug_sell_order (account_id, symbol, quantity) values (p_account_id, p_symbol, p_quantity);
end;
/
