"""Run the same proof fixtures with the default and Lean-enabled builds."""

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest
from efct import _core
from efct.cli import main
from efct.frontend import encode_source

LEAN_ENABLED = os.environ.get("EFCT_TEST_LEAN") == "1"
MODULE = """import efct

_efct = efct.pure()

@efct.pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        print("unreachable")
    return x * 2
"""


def diagnostics(source: str) -> list[dict[str, object]]:
    return json.loads(_core.check_ast(encode_source(source.encode("utf-8"), "fixture.py")))


def fixture(body: str) -> str:
    return f"""import efct

@efct.pure()
def calculate(x: int, y: int) -> int:
{body}
"""


@pytest.mark.parametrize(
    ("body", "diagnostic"),
    [
        (
            '    if x + 1 <= x:\n        print("unreachable")\n    return x',
            "undeclared effect console",
        ),
        (
            '    if x + 1 > x:\n        return x\n    else:\n        print("unreachable")\n    return y',
            "undeclared effect console",
        ),
        (
            '    if x < y:\n        if y <= x:\n            print("unreachable")\n    return x',
            "undeclared effect console",
        ),
        (
            "    if y == 0:\n        return 0\n    else:\n        return x // y",
            "ZeroDivisionError",
        ),
        (
            "    if y == 0:\n        return 0\n    return x % y",
            "ZeroDivisionError",
        ),
        (
            "    if y >= -2:\n        if y < 2:\n            return (x, 5)[y]\n    return 0",
            "IndexError",
        ),
    ],
)
def test_proofs_refine_the_same_sources_only_when_enabled(body: str, diagnostic: str) -> None:
    result = diagnostics(fixture(body))
    if LEAN_ENABLED:
        assert result == []
    else:
        assert any(diagnostic in str(item["message"]) for item in result)


@pytest.mark.parametrize(
    ("body", "diagnostic"),
    [
        ('    if x > 0:\n        print("reachable")\n    return x', "undeclared effect console"),
        ('    if x + 1 <= y:\n        print("reachable")\n    return x', "undeclared effect console"),
        ('    if x // 0 > x:\n        print("reachable")\n    return x', "ZeroDivisionError"),
        ("    if x + 1 <= x:\n        unknown_function()\n    return x", "unknown_function"),
        ("    if y != 0:\n        y = 0\n        return x // y\n    return 0", "ZeroDivisionError"),
        ("    if y != 0:\n        pass\n    return x // y", "ZeroDivisionError"),
        ("    if y <= 2:\n        return (x, 5)[y]\n    return 0", "IndexError"),
        ('    z: int\n    if z + 1 <= z:\n        print("possible")\n    return x', "undeclared effect console"),
        ("    assert x + 1 > x\n    return x", "AssertionError"),
    ],
)
def test_lean_does_not_discard_reachable_or_unmodeled_behavior(body: str, diagnostic: str) -> None:
    assert any(diagnostic in str(item["message"]) for item in diagnostics(fixture(body)))


def test_cli_project_check_and_run(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    dependency = tmp_path / "lean_fixture.py"
    dependency.write_text(MODULE, encoding="utf-8")
    app = tmp_path / "app.py"
    app.write_text(
        """import efct
from lean_fixture import calculate

_efct = efct.effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")

@efct.pure()
def caller(x: int) -> int:
    return calculate(x)

print(caller(21))
""",
        encoding="utf-8",
    )

    assert main(["check", str(tmp_path)]) == (0 if LEAN_ENABLED else 1)
    report = capsys.readouterr().out
    if not LEAN_ENABLED:
        assert "undeclared effect console" in report
    assert main(["run", str(app)]) == (0 if LEAN_ENABLED else 1)
    report = capsys.readouterr().out
    if LEAN_ENABLED:
        assert report == "42\n"
    else:
        assert "undeclared effect console" in report
        assert "42\n" not in report


@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_import_call_and_exact_int_runtime_contract(tmp_path: Path) -> None:
    (tmp_path / "lean_fixture.py").write_text(MODULE, encoding="utf-8")
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            """import lean_fixture, efct
class IntSubclass(int):
    pass
assert lean_fixture.calculate(10**50) == 2 * 10**50
for invalid in (True, IntSubclass(1)):
    try:
        lean_fixture.calculate(invalid)
    except efct.EfctContractError:
        pass
    else:
        raise AssertionError("expected exact int")
""",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout == ""
