import random
from datetime import date

import db
import oracledb
import pytest

# SAO: tham chiếu 27.000, trần 28.850, sàn 25.150


def refused(code):
    return pytest.raises(oracledb.DatabaseError, match=f"ORA-{code}")


def cash(conn, account):
    return db.refcursor(conn, "pkg_query.account_summary", account)[0]


def stock(conn, account, symbol="SAO"):
    return next(r for r in db.refcursor(conn, "pkg_query.holdings", account) if r["symbol"] == symbol)


def trades(conn):
    return db.rows(conn, "select buy_order_id, sell_order_id, price, quantity from trade order by trade_id")


def order(conn, order_id):
    return db.rows(conn, "select status, filled, hold_amount from orders where order_id = :id", id=order_id)[0]


# ---------- kiểm tra lệnh ----------

@pytest.mark.parametrize("args, code", [
    (("TK9999", "SAO", "B", 27000, 100), 20101),
    (("TK0001", "XXX", "B", 27000, 100), 20102),
    (("TK0001", "SAO", "B", 28900, 100), 20103),   # trên giá trần
    (("TK0001", "SAO", "B", 25100, 100), 20103),   # dưới giá sàn
    (("TK0001", "SAO", "B", 27020, 100), 20103),   # sai bước giá
    (("TK0001", "SAO", "B", 27000, 150), 20104),   # lô lẻ
    (("TK0001", "SAO", "B", 27000, -100), 20104),
    (("TK0001", "BIE", "B", 98400, 90000), 20106), # quá tiền
    (("TK0001", "SAO", "S", 27000, 20100), 20107), # quá số cổ phiếu
    (("TK0001", "SAO", "X", 27000, 100), 20110),
])
def test_invalid_orders_are_refused(conn, args, code):
    with refused(code):
        db.place(conn, *args)


def test_atc_order_is_refused_during_continuous_session(conn):
    with refused(20105):
        db.place(conn, "TK0001", "SAO", "B", None, 100, order_type="ATC")


def test_buy_holds_cash_and_cancel_releases_it(conn):
    order_id = db.place(conn, "TK0001", "SAO", "B", 26000, 1000)
    assert cash(conn, "TK0001")["held"] == 26_039_000            # 26.000.000 + 0,15%
    conn.cursor().callproc("pkg_trading.cancel_order", ["TK0001", order_id])
    assert cash(conn, "TK0001")["held"] == 0
    with refused(20108):
        conn.cursor().callproc("pkg_trading.cancel_order", ["TK0001", order_id])


def test_cannot_cancel_someone_elses_order(conn):
    order_id = db.place(conn, "TK0001", "SAO", "B", 26000, 1000)
    with refused(20108):
        conn.cursor().callproc("pkg_trading.cancel_order", ["TK0002", order_id])


def test_resending_the_same_order_does_not_duplicate_it(conn):
    first = db.place(conn, "TK0001", "SAO", "B", 26000, 100, ref="gui-lai")
    assert db.place(conn, "TK0001", "SAO", "B", 26000, 100, ref="gui-lai") == first
    assert cash(conn, "TK0001")["held"] == 2_603_900


# ---------- khớp liên tục ----------

def test_matches_best_price_then_earliest_order(conn):
    late_cheap = [db.place(conn, "TK0002", "SAO", "S", 27100, 300), db.place(conn, "TK0003", "SAO", "S", 27000, 200),
                  db.place(conn, "TK0004", "SAO", "S", 27000, 200)]
    buy = db.place(conn, "TK0001", "SAO", "B", 27100, 500)
    assert trades(conn) == [(buy, late_cheap[1], 27000, 200), (buy, late_cheap[2], 27000, 200), (buy, late_cheap[0], 27100, 100)]
    assert order(conn, buy) == ("FILLED", 500, 0)
    assert order(conn, late_cheap[0])[:2] == ("OPEN", 100)


def test_trade_uses_resting_price_and_returns_the_excess_hold(conn):
    db.place(conn, "TK0002", "SAO", "S", 26500, 100)
    db.place(conn, "TK0001", "SAO", "B", 27500, 300)
    summary = cash(conn, "TK0001")
    assert 2_000_000_000 - summary["balance"] == 2_650_000 + 3_975           # trả theo giá 26.500
    assert summary["held"] == 5_508_250                                      # 200 cổ còn lại giữ theo giá đặt 27.500


def test_seller_receives_net_cash_only_after_two_business_days(conn):
    db.place(conn, "TK0002", "SAO", "S", 27000, 1000)
    db.place(conn, "TK0001", "SAO", "B", 27000, 1000)
    seller = cash(conn, "TK0002")
    assert seller["balance"] == 2_000_000_000
    assert seller["pending_cash"] == 27_000_000 - 40_500 - 27_000
    buyer = stock(conn, "TK0001")
    assert (buyer["quantity"], buyer["pending"]) == (20000, 1000)
    assert db.rows(conn, "select distinct settle_date from settlement")[0][0].date() == date(2026, 12, 30)


def test_shares_bought_today_cannot_be_sold_yet(conn):
    db.place(conn, "TK0002", "SAO", "S", 27000, 1000)
    db.place(conn, "TK0001", "SAO", "B", 27000, 1000)
    db.place(conn, "TK0001", "SAO", "S", 28000, 20000)
    with refused(20107):
        db.place(conn, "TK0001", "SAO", "S", 28000, 100)


def test_account_cannot_trade_with_itself(conn):
    db.place(conn, "TK0001", "SAO", "S", 27000, 100)
    with refused(20109):
        db.place(conn, "TK0001", "SAO", "B", 27000, 100)


class Book:
    """Sổ lệnh viết lại bằng Python theo cách đơn giản nhất: mỗi lần tìm lệnh đối ứng tốt nhất, khớp, rồi lặp lại."""

    def __init__(self):
        self.orders, self.trades = [], []

    def place(self, order_id, account, side, price, quantity):
        me = [order_id, account, side, price, quantity]
        while me[4]:
            rivals = [o for o in self.orders if o[2] != side and o[4] and (o[3] <= price if side == "B" else o[3] >= price)]
            if not rivals:
                break
            best = min(rivals, key=lambda o: (o[3] if side == "B" else -o[3], o[0]))
            n = min(me[4], best[4])
            me[4] -= n
            best[4] -= n
            self.trades.append((order_id, best[0], best[3], n) if side == "B" else (best[0], order_id, best[3], n))
        self.orders.append(me)


@pytest.mark.parametrize("seed", range(4))
def test_random_orders_match_like_a_simple_reference_book(conn, seed):
    rng, book = random.Random(seed), Book()
    for _ in range(150):
        # mua và bán dùng hai nhóm tài khoản khác nhau để không vướng luật tự khớp
        side = rng.choice("BS")
        account = f"TK{rng.randint(1, 5) if side == 'B' else rng.randint(6, 10):04d}"
        price, quantity = 27000 + 50 * rng.randint(-8, 8), 100 * rng.randint(1, 9)
        book.place(db.place(conn, account, "SAO", side, price, quantity), account, side, price, quantity)
    assert len(book.trades) > 30
    assert trades(conn) == book.trades


# ---------- khớp định kỳ và hết ngày ----------

def test_auction_picks_the_price_with_most_volume(conn):
    cur = conn.cursor()
    b1 = db.place(conn, "TK0001", "SAO", "B", 26900, 500)
    s1 = db.place(conn, "TK0006", "SAO", "S", 27100, 400)
    s2 = db.place(conn, "TK0007", "SAO", "S", 27200, 600)
    cur.callproc("pkg_day.start_atc")
    with refused(20105):
        db.place(conn, "TK0001", "SAO", "B", 27000, 100)
    atc = db.place(conn, "TK0002", "SAO", "B", None, 700, order_type="ATC")
    price, volume = cur.var(int), cur.var(int)
    cur.callproc("pkg_trading.run_auction", ["SAO", price, volume])
    # Ở 27.100 khớp được 400, ở 27.200 khớp được 700
    assert (price.getvalue(), volume.getvalue()) == (27200, 700)
    assert trades(conn) == [(atc, s1, 27200, 400), (atc, s2, 27200, 300)]
    assert order(conn, b1)[0] == "OPEN"


@pytest.mark.parametrize("seed", range(5))
def test_auction_price_is_optimal(conn, seed):
    """Thử mọi giá có thể bằng Python: không giá nào khớp được nhiều hơn giá SQL chọn."""
    rng, cur = random.Random(seed), conn.cursor()
    conn.cursor().execute("update market_clock set phase = 'ATC'")
    book = []
    for i in range(40):
        side = rng.choice("BS")
        price, quantity = 27000 + 50 * rng.randint(-12, 12), 100 * rng.randint(1, 9)
        account = rng.randint(1, 5) if side == "B" else rng.randint(6, 10)
        # chèn thẳng vào sổ để có những lệnh giao giá nhau, như khi gom lệnh trong phiên định kỳ
        hold = -(-price * quantity * 10015 // 10000) if side == "B" else 0
        cur.execute("""insert into orders (client_ref, account_id, symbol, trade_date, side, order_type, price, quantity, hold_amount)
                       select :r, account_id, 'SAO', date '2026-12-28', :s, 'LO', :p, :q, :h from account where account_no = :a""",
                    r=f"dk{seed}-{i}", s=side, p=price, q=quantity, h=hold, a=f"TK{account:04d}")
        if side == "B":
            cur.execute("update cash_account set held = held + :h where account_id = (select account_id from account where account_no = :a)",
                        h=hold, a=f"TK{account:04d}")
        else:
            cur.execute("""update holding set held = held + :q where symbol = 'SAO'
                           and account_id = (select account_id from account where account_no = :a)""", q=quantity, a=f"TK{account:04d}")
        book.append((side, price, quantity))

    def matched(p):
        return min(sum(q for s, x, q in book if s == "B" and x >= p), sum(q for s, x, q in book if s == "S" and x <= p))

    price, volume = cur.var(int), cur.var(int)
    cur.callproc("pkg_trading.run_auction", ["SAO", price, volume])
    assert volume.getvalue() == max(matched(p) for p in range(26000, 28001, 50)) == matched(price.getvalue())
    assert sum(t[3] for t in trades(conn)) == volume.getvalue()


def test_full_day_cycle_settles_on_t_plus_2_and_skips_holidays(conn):
    cur = conn.cursor()
    db.place(conn, "TK0002", "SAO", "S", 27500, 1000)
    db.place(conn, "TK0001", "SAO", "B", 27500, 1000)
    waiting = db.place(conn, "TK0003", "SAO", "B", 25200, 500)

    def next_day(d):
        cur.callproc("pkg_day.start_atc")
        cur.callproc("pkg_day.close_day")
        cur.callproc("pkg_day.open_day", [d])

    next_day(date(2026, 12, 29))
    assert order(conn, waiting) == ("EXPIRED", 0, 0)
    assert cash(conn, "TK0003")["held"] == 0
    # giá đóng cửa hôm trước thành giá tham chiếu; trần 29.425 làm tròn xuống, sàn 25.575 làm tròn lên
    assert db.rows(conn, "select ref_price, ceil_price, floor_price from stock_price where symbol='SAO' and trade_date=date '2026-12-29'") \
        == [(27500, 29400, 25600)]
    assert stock(conn, "TK0001")["pending"] == 1000
    next_day(date(2026, 12, 30))
    assert stock(conn, "TK0001")["quantity"] == 21000
    assert cash(conn, "TK0002")["balance"] == 2_000_000_000 + 27_500_000 - 41_250 - 27_500
    # 30/12 thứ Tư cộng 2 ngày làm việc: bỏ qua 01/01 và cuối tuần
    assert db.rows(conn, "select pkg_core.add_business_days(date '2026-12-30', 2) from dual")[0][0].date() == date(2027, 1, 4)
    next_day(date(2026, 12, 31))
    cur.callproc("pkg_day.start_atc")
    cur.callproc("pkg_day.close_day")
    with refused(20105):
        cur.callproc("pkg_day.open_day", [date(2027, 1, 1)])


def test_failed_close_day_leaves_a_log_after_rollback(conn):
    count = "select count(*) from error_log where module = 'pkg_day.close_day' and message like 'ORA-20105%' and detail is not null"
    before = db.rows(conn, count)[0][0]
    with refused(20105):   # chưa qua phiên ATC nên chưa được đóng
        conn.cursor().callproc("pkg_day.close_day")
    conn.rollback()
    assert db.rows(conn, count)[0][0] == before + 1
