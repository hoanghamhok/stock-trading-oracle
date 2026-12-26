import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import db  # noqa: E402
import run  # noqa: E402


@pytest.fixture(scope="session")
def schema():
    with db.connect() as c:
        run.setup(c)


@pytest.fixture
def conn(schema):
    """Mỗi test chạy trong một transaction rồi hoàn tác, nên các test không ảnh hưởng nhau."""
    with db.connect() as c:
        yield c
        assert db.rows(c, "select * from v_integrity_issue") == []
        c.rollback()
