"""Điều khiển project.

    python run.py up       bật Oracle trong Docker
    python run.py setup    dựng lại schema và dữ liệu mẫu, mở phiên 28/12/2026
    python run.py demo     đặt vài trăm lệnh ngẫu nhiên để màn hình có dữ liệu
    python run.py close    khớp định kỳ, đóng phiên, mở ngày giao dịch tiếp theo
    python run.py check    kiểm tra sổ sách có khớp nhau không
"""
import argparse
import random
import subprocess
import sys
import time
from datetime import date, timedelta

import db
import oracledb


def up():
    db.env("ORACLE_PASSWORD")
    subprocess.run(["docker", "compose", "up", "-d"], cwd=db.ROOT, check=True)
    for _ in range(300):
        try:
            db.connect().close()
            return print("Oracle đã sẵn sàng ở " + db.DSN)
        except oracledb.Error:
            time.sleep(1)
    sys.exit("Oracle chưa trả lời sau 5 phút, xem: docker logs trading-oracle")


def setup(conn):
    db.deploy(conn)
    conn.cursor().callproc("pkg_day.open_day", [date(2026, 12, 28)])
    conn.commit()


def demo(conn, count=400, seed=7) -> tuple[int, int]:
    """Đặt lệnh ngẫu nhiên quanh giá tham chiếu. Lệnh bị từ chối đúng luật thì bỏ qua."""
    rng, ok, refused = random.Random(seed), 0, 0
    prices = db.rows(conn, """select symbol, ref_price, floor_price, ceil_price from stock_price
                              where trade_date = (select trade_date from market_clock)""")
    for _ in range(count):
        symbol, ref, floor, ceil = rng.choice(prices)
        price = ref * (1 + rng.gauss(0, 0.012))
        tick = 10 if price < 10_000 else 50 if price < 50_000 else 100
        price = min(max(round(price / tick) * tick, floor), ceil)
        try:
            db.place(conn, f"TK{rng.randint(1, 10):04d}", symbol, rng.choice("BS"), price, rng.randint(1, 20) * 100)
            conn.commit()
            ok += 1
        except oracledb.DatabaseError as e:
            conn.rollback()
            if not 20101 <= e.args[0].code <= 20110:
                raise
            refused += 1
    return ok, refused


def close(conn) -> date:
    cur = conn.cursor()
    cur.callproc("pkg_day.start_atc")
    conn.commit()
    cur.callproc("pkg_day.close_day")
    conn.commit()
    day = db.rows(conn, "select trade_date from market_clock")[0][0] + timedelta(days=1)
    while True:  # ngày nghỉ thì thử ngày kế tiếp
        try:
            cur.callproc("pkg_day.open_day", [day])
            conn.commit()
            return day.date()
        except oracledb.DatabaseError as e:
            conn.rollback()
            if "không phải ngày giao dịch" not in str(e):
                raise
            day += timedelta(days=1)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command", choices=["up", "setup", "demo", "close", "check"])
    a = p.parse_args()
    if a.command == "up":
        up()
        sys.exit()
    with db.connect() as c:
        if a.command == "setup":
            setup(c)
            print("Đã dựng schema, phiên 28/12/2026 đang mở. 10 tài khoản TK0001 đến TK0010.")
        elif a.command == "demo":
            print("Nhận {} lệnh, từ chối {} lệnh".format(*demo(c)))
        elif a.command == "close":
            print(f"Đã đóng phiên. Phiên mới: {close(c):%d/%m/%Y}")
        else:
            bad = db.rows(c, "select * from v_integrity_issue")
            print("Sổ sách khớp" if not bad else "\n".join(map(str, bad)))
            sys.exit(bool(bad))
