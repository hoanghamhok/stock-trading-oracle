"""Nhiều phiên cùng giao dịch thật (có commit). Chạy trên schema dựng lại riêng cho file này."""
import random
import threading
import time

import db
import oracledb
import pytest
import run


@pytest.fixture(scope="module")
def fresh():
    with db.connect() as c:
        run.setup(c)
        yield c
        run.setup(c)


def in_parallel(count, work):
    errors, barrier = [], threading.Barrier(count)

    def body(i):
        try:
            with db.connect() as c:
                barrier.wait()
                work(i, c)
        except Exception as e:  # noqa: BLE001 - gom lại để báo trong luồng chính
            errors.append(e)

    threads = [threading.Thread(target=body, args=(i,)) for i in range(count)]
    [t.start() for t in threads]
    [t.join(120) for t in threads]
    assert not any(t.is_alive() for t in threads), "có phiên bị treo"
    assert errors == []


def test_same_shares_cannot_be_sold_twice(fresh):
    """8 phiên cùng bán hết 20.000 cổ của một tài khoản: đúng một phiên được nhận."""
    results = []

    def sell(i, c):
        try:
            db.place(c, "TK0001", "DEN", "S", 9000, 20000)
            c.commit()
            results.append("ok")
        except oracledb.DatabaseError as e:
            assert e.args[0].code == 20107
            results.append("refused")

    in_parallel(8, sell)
    assert sorted(results) == ["ok"] + ["refused"] * 7


def while_account_is_locked(account, works):
    """Giữ khoá một tài khoản, cho các phiên chạy tới chỗ phải chờ khoá đó, rồi thả ra cùng lúc.

    Nhờ vậy thời điểm dễ sinh lỗi luôn xảy ra, không phụ thuộc may rủi như khi chạy ngẫu nhiên.
    """
    results = [None] * len(works)

    def body(i, c):
        try:
            works[i](c)
            c.commit()
            results[i] = "ok"
        except oracledb.DatabaseError as e:
            c.rollback()
            results[i] = e.args[0].code

    with db.connect() as holder:
        holder.cursor().execute("""select 1 from cash_account where account_id =
                                   (select account_id from account where account_no = :a) for update""", a=account)
        runner = threading.Thread(target=in_parallel, args=(len(works), body))
        runner.start()
        time.sleep(2)
        holder.rollback()
        runner.join(60)
    return results


def test_same_cash_cannot_be_spent_on_two_symbols(fresh):
    """Hai mã khác nhau nên khoá mã không giúp gì, chỉ khoá tài khoản mới chặn được."""
    results = while_account_is_locked("TK0002", [lambda c: db.place(c, "TK0002", "SAO", "B", 25200, 75000),
                                                 lambda c: db.place(c, "TK0002", "LUA", "B", 61000, 31000)])
    assert sorted(map(str, results)) == ["20106", "ok"]


def test_opposite_orders_between_same_accounts_do_not_deadlock(fresh):
    """TK0003 mua SAO của TK0005 và TK0009, cùng lúc TK0009 bán BIE cho TK0003 và TK0005."""
    for seller in ("TK0005", "TK0009"):
        db.place(fresh, seller, "SAO", "S", 26000, 100)
    for buyer in ("TK0003", "TK0005"):
        db.place(fresh, buyer, "BIE", "B", 95000, 100)
    fresh.commit()
    results = while_account_is_locked("TK0005", [lambda c: db.place(c, "TK0003", "SAO", "B", 26000, 200),
                                                 lambda c: db.place(c, "TK0009", "BIE", "S", 95000, 200)])
    assert results == ["ok", "ok"]
    assert db.rows(fresh, "select * from v_integrity_issue") == []


def test_busy_market_has_no_deadlock_and_books_stay_balanced(fresh):
    """12 phiên đặt và huỷ lệnh ngẫu nhiên trên 4 mã, 10 tài khoản. Có deadlock (ORA-00060) thì in_parallel sẽ báo lỗi."""
    symbols = {"SAO": (27000, 50), "BIE": (92000, 100), "LUA": (65000, 100), "DEN": (8500, 10)}
    done = []

    def trade(i, c):
        rng = random.Random(i)
        mine = []
        for _ in range(60):
            symbol, (ref, tick) = rng.choice(list(symbols.items()))
            account = f"TK{rng.randint(1, 10):04d}"
            try:
                if mine and rng.random() < 0.2:
                    c.cursor().callproc("pkg_trading.cancel_order", mine.pop(rng.randrange(len(mine))))
                else:
                    mine.append((account, db.place(c, account, symbol, rng.choice("BS"), ref + tick * rng.randint(-5, 5), 100 * rng.randint(1, 10))))
                c.commit()
                done.append(1)
            except oracledb.DatabaseError as e:
                c.rollback()
                if not 20101 <= e.args[0].code <= 20110:
                    raise

    in_parallel(12, trade)
    assert len(done) > 400
    assert db.rows(fresh, "select count(*) from trade")[0][0] > 100
    assert db.rows(fresh, "select * from v_integrity_issue") == []
    # không mã nào còn lệnh mua giá cao hơn hoặc bằng lệnh bán đang chờ
    assert db.rows(fresh, """select symbol from v_order_book group by symbol
        having max(case side when 'B' then price end) >= min(case side when 'S' then price end)""") == []


def test_order_book_index_holds_open_orders_only(fresh):
    """validate structure đếm đúng số dòng đang có trong index, không phải số ước lượng."""
    fresh.cursor().execute("analyze index ix_orders_book validate structure")
    in_index = db.rows(fresh, "select lf_rows - del_lf_rows from index_stats")[0][0]
    opened, total = db.rows(fresh, "select count(open_symbol), count(*) from orders")[0]
    assert 0 < in_index == opened < total
