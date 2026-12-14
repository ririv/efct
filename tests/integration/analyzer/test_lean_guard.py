"""Integration cases for the opt-in Lean guard backend.

Set EFCT_TEST_LEAN=1 only after building the native extension with
EFCT_EXPERIMENTAL_LEAN_BIN pointing to a trusted Lean compiler.
"""
import json
import os

import pytest

from efct import _core
from efct.frontend import encode_source


def diagnostics(source: str) -> list[dict[str, object]]:
    return json.loads(_core.check_ast(encode_source(source.encode("utf-8"), "fixture.py")))


def test_reachable_console_remains_an_effect() -> None:
    source = """import efct

@efct.pure()
def calculate(x: int) -> int:
    if x > 0:
        print("reachable")
    return x
"""
    assert any("undeclared effect" in str(d["message"]) for d in diagnostics(source))


@pytest.mark.skipif(os.environ.get("EFCT_TEST_LEAN") != "1", reason="requires Lean-enabled build")
@pytest.mark.parametrize(
    "condition, body",
    [
        ("x + 1 <= x", '        print("unreachable")'),
        ("x + 1 > x", "        pass\n    else:\n        print('unreachable')"),
        ("x - x != 0", '        print("unreachable")'),
    ],
)
def test_lean_removes_unreachable_console(condition: str, body: str) -> None:
    source = f"""import efct

@efct.pure()
def calculate(x: int) -> int:
    if {condition}:
{body}
    return x
"""
    assert diagnostics(source) == []


@pytest.mark.skipif(os.environ.get("EFCT_TEST_LEAN") != "1", reason="requires Lean-enabled build")
def test_lean_does_not_remove_guard_evaluation_effects() -> None:
    source = """import efct

@efct.pure()
def calculate(x: int) -> int:
    if x // 0 > x:
        print("unreachable")
    return x
"""
    assert diagnostics(source)


@pytest.mark.skipif(os.environ.get("EFCT_TEST_LEAN") != "1", reason="requires Lean-enabled build")
def test_lean_does_not_skip_unknown_calls_in_dead_code() -> None:
    source = """import efct

@efct.pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        unknown_function()
    return x
"""
    assert diagnostics(source)
