"""Tái hiện ba sự cố rồi chứng minh bản sửa. Tạo vài bảng và thủ tục tạm, chạy xong tự xoá.

    python incidents/reproduce.py
"""
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import db  # noqa: E402
import oracledb  # noqa: E402

HERE = Path(__file__).resolve().parent


def two_sessions(first, second) -> list:
    """Chạy hai việc cùng lúc ở hai phiên, trả về 'ok' hoặc mã lỗi của từng phiên."""
    results, barrier = [None, None], threading.Barrier(2)

    def body(i, work):
        with db.connect() as c:
            barrier.wait()
            try:
                work(c)
                c.commit()
                results[i] = "ok"
            except oracledb.DatabaseError as e:
                c.rollback()
                results[i] = f"ORA-{e.args[0].code:05d}"

    threads = [threading.Thread(target=body, args=(i, w)) for i, w in enumerate((first, second))]
    [t.start() for t in threads]
    [t.join() for t in threads]
    return results


def oversell(conn):
    cur = conn.cursor()
    cur.execute("create table bug_sell_order (account_id number, symbol varchar2(10), quantity number)")
    db.execute_file(conn, HERE / "01_ban_qua_so_du.sql")
    account, owned = db.rows(conn, "select account_id, quantity - held from holding where symbol = 'DEN' and quantity - held > 0 order by 1 fetch first 1 row only")[0]
    account_no = db.rows(conn, "select account_no from account where account_id = :a", a=account)[0][0]

    def buggy(c):
        c.cursor().callproc("bug_sell_no_lock", [account, "DEN", owned, 1])

    print(f"1. Bán quá số dư. Tài khoản có {owned:,} cổ, hai phiên cùng bán hết.")
    print("   bản lỗi:", two_sessions(buggy, buggy), f"-> đã nhận bán {db.rows(conn, 'select sum(quantity) from bug_sell_order')[0][0]:,} cổ")
    placed = []
    ceiling = db.rows(conn, "select ceil_price from stock_price where symbol='DEN' and trade_date=(select trade_date from market_clock)")[0][0]

    def fixed(c):
        placed.append(db.place(c, account_no, "DEN", "S", ceiling, owned))

    print("   bản sửa:", two_sessions(fixed, fixed), "-> phiên thứ hai bị từ chối đúng lý do\n")
    for order_id in placed:   # trả lại trạng thái ban đầu
        if db.rows(conn, "select status from orders where order_id = :i", i=order_id)[0][0] == "OPEN":
            cur.callproc("pkg_trading.cancel_order", [account_no, order_id])
    conn.commit()


def deadlock(conn):
    db.execute_file(conn, HERE / "02_deadlock.sql")
    print("2. Deadlock. Phiên 1: TK1 mua của TK2. Phiên 2: TK2 mua của TK1.")
    for label, proc in (("bản lỗi:", "bug_lock_buyer_first"), ("bản sửa:", "fix_lock_in_order")):
        start = time.perf_counter()
        result = two_sessions(lambda c: c.cursor().callproc(proc, [1, 2, 1]), lambda c: c.cursor().callproc(proc, [2, 1, 1]))
        print(f"   {label} {result} sau {time.perf_counter() - start:.1f}s")
    print()


def slow_history(conn):
    cur = conn.cursor()
    cur.execute("""create table bug_order_history as
        select rownum as order_id, 'TK' || to_char(mod(rownum * 7919, 5000), 'FM0000') as account_no,
               date '2026-01-01' + numtodsinterval(mod(rownum * 104729, 31536000), 'SECOND') as entered_at,
               100 * (1 + mod(rownum, 50)) as quantity, rpad('x', 60, 'x') as note
        from (select level from dual connect by level <= 1000) cross join (select level from dual connect by level <= 1000)""")
    cur.execute("create index ix_bug_history on bug_order_history (entered_at)")
    cur.callproc("dbms_stats.gather_table_stats", [None, "BUG_ORDER_HISTORY"])
    slow = "select count(*), sum(quantity) from bug_order_history where trunc(entered_at) = date '2026-06-15' and account_no = 'TK0042'"
    fast = """select count(*), sum(quantity) from bug_order_history
              where entered_at >= date '2026-06-15' and entered_at < date '2026-06-16' and account_no = 'TK0042'"""
    print("3. Tra lịch sử lệnh chậm, 1 triệu dòng.")
    before = explain(conn, "trunc() trên cột, index theo ngày bị bỏ qua", slow)
    after = explain(conn, "điều kiện theo khoảng, dùng được index cũ", fast)
    cur.execute("create index ix_bug_history2 on bug_order_history (account_no, entered_at, quantity)")
    best = explain(conn, "thêm index (tài khoản, ngày, khối lượng)", fast)
    assert before == after == best, "ba câu phải cho cùng kết quả"


def explain(conn, label, sql):
    """Số khối đọc và cách đọc bảng lấy từ plan thật của lần chạy, không phải plan ước lượng."""
    cur = conn.cursor()
    tagged = sql.replace("select", "select /*+ gather_plan_statistics */", 1)
    for _ in range(2):   # lần đầu để nạp dữ liệu vào bộ nhớ
        result = cur.execute(tagged).fetchall()
    sql_id, child = db.rows(conn, "select sql_id, child_number from v$sql where sql_text like :t order by last_active_time desc fetch first 1 row only",
                            t=tagged.splitlines()[0][:80] + "%")[0]
    steps = db.rows(conn, """select operation || ' ' || options || ' ' || object_name, last_cr_buffer_gets, last_elapsed_time / 1000
                             from v$sql_plan_statistics_all where sql_id = :s and child_number = :c and object_name is not null order by id""", s=sql_id, c=child)
    total, ms = db.rows(conn, """select last_cr_buffer_gets, last_elapsed_time / 1000 from v$sql_plan_statistics_all
                                 where sql_id = :s and child_number = :c and id = 1""", s=sql_id, c=child)[0]
    print(f"   {label:48}{total:>8,} khối {ms:>8.1f} ms   {' + '.join(x[0] for x in steps)}")
    return result


def allow_reading_plans():
    """Xem plan thật cần quyền trên hai view hệ thống, do SYSTEM cấp."""
    with oracledb.connect(user="system", password=db.env("ORACLE_PASSWORD"), dsn=db.DSN) as admin:
        admin.cursor().execute("grant select_catalog_role to trading")
        admin.cursor().execute("alter user trading default role all")


def cleanup(conn):
    cur = conn.cursor()
    for kind, name in (("procedure", "bug_sell_no_lock"), ("procedure", "bug_lock_buyer_first"), ("procedure", "fix_lock_in_order"),
                       ("table", "bug_sell_order"), ("table", "bug_order_history")):
        cur.execute(f"drop {kind} if exists {name}" + (" purge" if kind == "table" else ""))


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    allow_reading_plans()
    with db.connect() as c:
        cleanup(c)
        try:
            oversell(c)
            deadlock(c)
            slow_history(c)
        finally:
            cleanup(c)
