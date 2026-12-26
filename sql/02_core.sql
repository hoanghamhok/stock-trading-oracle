create or replace package pkg_core as
    -- Mã lỗi nghiệp vụ. Client dựa vào mã, không dựa vào câu chữ.
    e_account constant pls_integer := -20101;
    e_symbol  constant pls_integer := -20102;
    e_price   constant pls_integer := -20103;
    e_lot     constant pls_integer := -20104;
    e_phase   constant pls_integer := -20105;
    e_cash    constant pls_integer := -20106;
    e_stock   constant pls_integer := -20107;
    e_order   constant pls_integer := -20108;
    e_self    constant pls_integer := -20109;
    e_input   constant pls_integer := -20110;

    function param(p_name varchar2) return number result_cache;
    function trade_date return date;
    function phase return varchar2;
    function is_business_day(p_date date) return boolean;
    function add_business_days(p_date date, p_days pls_integer) return date;
    function tick_size(p_price number) return number deterministic;
    procedure log_error(p_module varchar2, p_message varchar2, p_detail varchar2 default null);

    -- Khoá tài khoản. Phải gọi trước mọi thay đổi tiền hoặc chứng khoán.
    procedure lock_account(p_account_id number);
    procedure move_cash(p_account_id number, p_amount number, p_reason varchar2, p_ref_id number);
    procedure move_stock(p_account_id number, p_symbol varchar2, p_quantity number, p_reason varchar2, p_ref_id number);

    procedure open_account(p_account_no varchar2, p_full_name varchar2, o_account_id out number);
    procedure deposit_cash(p_account_no varchar2, p_amount number);
    procedure deposit_stock(p_account_no varchar2, p_symbol varchar2, p_quantity number);
    function account_id_of(p_account_no varchar2) return number;
end pkg_core;
/
create or replace package body pkg_core as

    function param(p_name varchar2) return number result_cache is
        v number;
    begin
        select value into v from app_param where name = p_name;
        return v;
    end;

    function trade_date return date is
        v date;
    begin
        select trade_date into v from market_clock;
        return v;
    end;

    function phase return varchar2 is
        v market_clock.phase%type;
    begin
        select phase into v from market_clock;
        return v;
    end;

    function is_business_day(p_date date) return boolean is
        n number;
    begin
        -- trunc(d) - trunc(d,'IW') = 0 là thứ Hai, không phụ thuộc cài đặt ngôn ngữ của phiên
        if trunc(p_date) - trunc(p_date, 'IW') >= 5 then
            return false;
        end if;
        select count(*) into n from holiday where holiday_date = trunc(p_date);
        return n = 0;
    end;

    function add_business_days(p_date date, p_days pls_integer) return date is
        d date := trunc(p_date);
        n pls_integer := 0;
    begin
        while n < p_days loop
            d := d + 1;
            if is_business_day(d) then
                n := n + 1;
            end if;
        end loop;
        return d;
    end;

    function tick_size(p_price number) return number deterministic is
    begin
        return case when p_price < 10000 then 10 when p_price < 50000 then 50 else 100 end;
    end;

    -- Transaction riêng: giao dịch chính bị rollback thì dòng log vẫn còn
    procedure log_error(p_module varchar2, p_message varchar2, p_detail varchar2 default null) is
        pragma autonomous_transaction;
    begin
        insert into error_log (module, message, detail)
        values (substr(p_module, 1, 60), substr(p_message, 1, 4000), substr(p_detail, 1, 4000));
        commit;
    end;

    procedure lock_account(p_account_id number) is
        n number;
    begin
        select account_id into n from cash_account where account_id = p_account_id for update;
    end;

    procedure move_cash(p_account_id number, p_amount number, p_reason varchar2, p_ref_id number) is
    begin
        update cash_account set balance = balance + p_amount where account_id = p_account_id;
        insert into cash_ledger (account_id, amount, reason, ref_id, trade_date)
        values (p_account_id, p_amount, p_reason, p_ref_id, trade_date);
    end;

    procedure move_stock(p_account_id number, p_symbol varchar2, p_quantity number, p_reason varchar2, p_ref_id number) is
    begin
        update holding set quantity = quantity + p_quantity where account_id = p_account_id and symbol = p_symbol;
        if sql%rowcount = 0 then
            insert into holding (account_id, symbol, quantity) values (p_account_id, p_symbol, p_quantity);
        end if;
        insert into stock_ledger (account_id, symbol, quantity, reason, ref_id, trade_date)
        values (p_account_id, p_symbol, p_quantity, p_reason, p_ref_id, trade_date);
    end;

    function account_id_of(p_account_no varchar2) return number is
        v_id     number;
        v_status account.status%type;
    begin
        select account_id, status into v_id, v_status from account where account_no = p_account_no;
        if v_status <> 'ACTIVE' then
            raise_application_error(e_account, 'Tài khoản ' || p_account_no || ' đang bị khoá');
        end if;
        return v_id;
    exception
        when no_data_found then
            raise_application_error(e_account, 'Không có tài khoản ' || p_account_no);
    end;

    procedure open_account(p_account_no varchar2, p_full_name varchar2, o_account_id out number) is
    begin
        insert into account (account_no, full_name) values (p_account_no, p_full_name) returning account_id into o_account_id;
        insert into cash_account (account_id) values (o_account_id);
    end;

    procedure deposit_cash(p_account_no varchar2, p_amount number) is
        v_id number := account_id_of(p_account_no);
    begin
        if p_amount is null or p_amount <= 0 then
            raise_application_error(e_input, 'Số tiền nộp phải lớn hơn 0');
        end if;
        lock_account(v_id);
        move_cash(v_id, p_amount, 'DEPOSIT', null);
    end;

    procedure deposit_stock(p_account_no varchar2, p_symbol varchar2, p_quantity number) is
        v_id number := account_id_of(p_account_no);
    begin
        if p_quantity is null or p_quantity <= 0 then
            raise_application_error(e_input, 'Số cổ phiếu lưu ký phải lớn hơn 0');
        end if;
        lock_account(v_id);
        move_stock(v_id, p_symbol, p_quantity, 'DEPOSIT', null);
    end;
end pkg_core;
/
