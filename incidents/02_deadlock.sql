-- Bản LỖI: khoá người mua trước rồi tới người bán. Hai giao dịch ngược chiều nhau giữa hai tài khoản sẽ chờ nhau mãi.
create or replace procedure bug_lock_buyer_first(p_buyer number, p_seller number, p_pause number) as
begin
    pkg_core.lock_account(p_buyer);
    dbms_session.sleep(p_pause);
    pkg_core.lock_account(p_seller);
end;
/
-- Bản ĐÚNG: luôn khoá tài khoản có số nhỏ trước, bất kể ai mua ai bán.
create or replace procedure fix_lock_in_order(p_buyer number, p_seller number, p_pause number) as
begin
    pkg_core.lock_account(least(p_buyer, p_seller));
    dbms_session.sleep(p_pause);
    pkg_core.lock_account(greatest(p_buyer, p_seller));
end;
/
