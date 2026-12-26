"""Kết nối Oracle và triển khai các file trong sql/."""
import os
import re
import secrets
from pathlib import Path

import oracledb

ROOT = Path(__file__).resolve().parent
ENV = ROOT / ".env"
DSN = "127.0.0.1:15210/FREEPDB1"


def env(name: str) -> str:
    if os.environ.get(name):
        return os.environ[name]
    if not ENV.exists():
        ENV.write_text("".join(f"{n}=Aa1{secrets.token_hex(10)}\n" for n in ("ORACLE_PASSWORD", "TRADING_PASSWORD")), encoding="ascii")
    return dict(line.split("=", 1) for line in ENV.read_text(encoding="ascii").split())[name]


def connect() -> oracledb.Connection:
    return oracledb.connect(user="trading", password=env("TRADING_PASSWORD"), dsn=DSN)


def statements(text: str):
    """Tách file thành từng lệnh: khối PL/SQL kết thúc bằng dòng '/', lệnh thường kết thúc bằng ';' cuối dòng."""
    buffer, plsql = [], False
    for line in text.splitlines():
        if not buffer and (not line.strip() or line.strip().startswith("--")):
            continue
        buffer.append(line)
        joined = "\n".join(buffer)
        code = re.sub(r"\A\s*(/\*.*?\*/\s*)*", "", joined, flags=re.S)
        plsql = bool(re.match(r"(create\s+or\s+replace\s+(package|procedure|function|trigger)|declare|begin)\b", code, re.I))
        if plsql and line.strip() == "/":
            yield "\n".join(buffer[:-1])
            buffer = []
        elif not plsql and code and re.sub(r"\s+--[^']*$", "", line).rstrip().endswith(";"):
            yield re.sub(r";\s*(--[^']*)?$", "", joined)
            buffer = []
    if "".join(buffer).strip():
        raise ValueError("Lệnh chưa kết thúc: " + "\n".join(buffer)[:200])


def execute_file(conn, file: Path):
    cur = conn.cursor()
    for sql in statements(file.read_text(encoding="utf-8")):
        try:
            cur.execute(sql)
        except oracledb.Error as e:
            raise RuntimeError(f"{file.name}: {e}\n{sql[:300]}") from e
    cur.execute("select name, line, text from user_errors where attribute = 'ERROR' order by name, sequence")
    if errors := cur.fetchall():
        raise RuntimeError(f"{file.name}: lỗi biên dịch\n" + "\n".join(f"{n}:{l} {t}" for n, l, t in errors))


def deploy(conn):
    """Dựng lại schema từ đầu."""
    cur = conn.cursor()
    cur.execute("""begin
        for o in (select object_type, object_name from user_objects where object_type in ('VIEW','PACKAGE','PROCEDURE')) loop
            execute immediate 'drop ' || o.object_type || ' ' || o.object_name;
        end loop;
        for t in (select table_name from user_tables) loop
            execute immediate 'drop table ' || t.table_name || ' cascade constraints purge';
        end loop; end;""")
    for file in sorted((ROOT / "sql").glob("*.sql")):
        execute_file(conn, file)


def rows(conn, sql: str, **params) -> list:
    return conn.cursor().execute(sql, params).fetchall()


def refcursor(conn, procedure: str, *args) -> list[dict]:
    out = conn.cursor()
    conn.cursor().callproc(procedure, [*args, out])
    names = [d[0].lower() for d in out.description]
    return [dict(zip(names, r)) for r in out]


def place(conn, account, symbol, side, price, quantity, ref=None, order_type="LO") -> int:
    cur = conn.cursor()
    order_id = cur.var(int)
    cur.callproc("pkg_trading.place_order", [account, symbol, side, order_type, price, quantity, ref or secrets.token_hex(12), order_id])
    return order_id.getvalue()
