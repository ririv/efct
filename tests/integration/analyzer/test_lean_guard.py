"""Run the same proof fixtures with the default and Lean-enabled builds."""

import json
import subprocess
import sys
from pathlib import Path

import pytest
from efct import _core
from efct.cli import main
from efct.frontend import encode_source, prepare_module

from tests.proof_backend import LEAN_ENABLED, assert_lean_unproved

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


def assert_rejected(result: list[dict[str, object]], rust_message: str) -> None:
    if LEAN_ENABLED:
        assert any(item["code"] == "P1601" for item in result), result
    else:
        assert any(rust_message in str(item["message"]) for item in result), result


@pytest.mark.parametrize("contract", ["pure()", "pure", "effects", 'effects("clock")'])
@pytest.mark.parametrize("list_size", [2, 17], ids=["modeled", "unmodeled"])
def test_selected_backend_is_required_for_each_function(contract: str, list_size: int) -> None:
    items = ", ".join(map(str, range(list_size)))
    result = diagnostics(
        f"""import efct
from time import time_ns

@efct.{contract}
def calculate() -> int:
    values = [{items}]
    return len(values){' + time_ns()' if contract.startswith('effects') else ''}
"""
    )
    if LEAN_ENABLED and list_size == 17:
        assert [(item["code"], item["function"]) for item in result] == [("P1601", "calculate")]
    else:
        assert result == []


def test_selected_backend_is_required_for_module_initialization() -> None:
    literal = "a" * 3000
    result = diagnostics(f"import efct\n_efct = efct.pure()\nlen({literal!r})\n")
    if LEAN_ENABLED:
        assert [item["code"] for item in result] == ["P1601"]
    else:
        assert result == []


def test_selected_lean_backend_requires_the_original_ast() -> None:
    literal = "a" * (128 * 1024)
    result = diagnostics(fixture(f"    return len({literal!r})"))
    if LEAN_ENABLED:
        assert [item["code"] for item in result] == ["P1601"]
        assert "AST is unavailable" in str(result[0]["message"])
    else:
        assert result == []


def test_failed_lean_proof_cannot_produce_runtime_plans() -> None:
    items = ", ".join(map(str, range(17)))
    source = fixture(f"    values = [{items}]\n    return len(values)")
    prepared, _ = prepare_module(source.encode(), "fixture.py")
    result = json.loads(_core.check_prepared_runtime(prepared))
    if LEAN_ENABLED:
        assert [item["code"] for item in result["diagnostics"]] == ["P1601"]
        assert result["plans"] == {}
    else:
        assert result["diagnostics"] == []
        assert "calculate" in result["plans"]


def test_failed_lean_proof_blocks_certification_at_import(tmp_path: Path) -> None:
    values = ", ".join(map(str, range(17)))
    (tmp_path / "fixture_module.py").write_text(
        fixture(f"    values = [{values}]\n    return len(values)"), encoding="utf-8"
    )
    result = subprocess.run(
        [sys.executable, "-c", "from fixture_module import calculate; print(calculate(1, 2))"],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    if LEAN_ENABLED:
        assert result.returncode != 0
        assert "P1601" in result.stderr or "Lean did not produce a checked proof" in result.stderr
        assert result.stdout == ""
    else:
        assert result.returncode == 0, result.stderr
        assert result.stdout == "17\n"


def test_failed_lean_proof_blocks_project_check_and_run(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    values = ", ".join(map(str, range(17)))
    script = tmp_path / "entry.py"
    script.write_text(
        f"""import efct
_efct = efct.effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")

@efct.pure()
def calculate() -> int:
    values = [{values}]
    return len(values)

print(calculate())
""",
        encoding="utf-8",
    )
    assert main(["check", str(tmp_path)]) == int(LEAN_ENABLED)
    assert ("P1601" in capsys.readouterr().out) == LEAN_ENABLED
    assert main(["run", str(script)]) == int(LEAN_ENABLED)
    output = capsys.readouterr().out
    if LEAN_ENABLED:
        assert "P1601" in output
        assert "17" not in output.splitlines()
    else:
        assert output == "17\n"


@pytest.mark.parametrize("safe", [True, False])
def test_ast_checks_clock_results(safe: bool) -> None:
    denominator = "first * first + 1" if safe else "time_ns() - first"
    result = diagnostics(
        f"""import efct
from time import time_ns

@efct.effects("clock")
def calculate(numerator: int) -> int:
    first = time_ns()
    return numerator // ({denominator})
"""
    )
    if LEAN_ENABLED and safe:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("capability", ["random", "clock"])
def test_ast_checks_api_arguments_handlers_and_allowed_effect(capability: str) -> None:
    result = diagnostics(
        f"""import efct
import random as rng

@efct.effects("{capability}")
def calculate(numerator: int, limit: int) -> int:
    if limit == 0:
        return 0
    try:
        chosen = rng.randint(0, 1 // limit)
    except ValueError:
        return 0
    return numerator // (chosen * chosen + 1)
"""
    )
    if capability == "clock":
        assert_rejected(result, "undeclared effect random")
    elif LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize(("call", "mode"), [("open", "w"), ("io.open", "w"), ("io.open", "r+")])
def test_ast_checks_file_modes(call: str, mode: str) -> None:
    result = diagnostics(
        f"""import efct
import io

@efct.effects("file.write")
def calculate(path: str, denominator: int) -> int:
    try:
        {call}(path, "{mode}")
    except (OSError, ValueError):
        return 0
    return 1 // (denominator * denominator + 1)
"""
    )
    if mode == "r+":
        assert_rejected(result, "undeclared effect file.read")
    elif LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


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
        pytest.param(
            '    if x < y and y <= x:\n        print("unreachable")\n    return x',
            "undeclared effect console",
            id="contradictory-compound-guard",
        ),
        pytest.param(
            "    if -2 <= y < 2:\n        return (x, 5)[y]\n    return 0",
            "IndexError",
            id="chained-signed-tuple-bounds",
        ),
        pytest.param(
            "    if y < 0 or y >= 2:\n        return 0\n    return (x, 5)[y]",
            "IndexError",
            id="reject-out-of-range-before-indexing",
        ),
        pytest.param(
            "    return x // y if not y == 0 else 0",
            "ZeroDivisionError",
            id="guarded-conditional-division",
        ),
        pytest.param(
            "    if y != 0 and x // y > 100:\n        return 1\n    return 0",
            "ZeroDivisionError",
            id="short-circuit-and",
        ),
        pytest.param(
            "    if y == 0 or x % y == 0:\n        return 1\n    return 0",
            "ZeroDivisionError",
            id="short-circuit-or",
        ),
        pytest.param(
            "    return x // (y * y + 1)",
            "ZeroDivisionError",
            id="positive-square-offset",
        ),
        pytest.param(
            '    if y * y < 0:\n        print("unreachable")\n    return x',
            "undeclared effect console",
            id="nonnegative-square",
        ),
        pytest.param(
            "    assert x + 1 > x\n    return x",
            "AssertionError",
            id="true-assertion",
        ),
    ],
)
def test_proofs_refine_the_same_sources_only_when_enabled(body: str, diagnostic: str) -> None:
    result = diagnostics(fixture(body))
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, diagnostic)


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
        ("    assert x + 1 > y\n    return x", "AssertionError"),
        pytest.param(
            '    if x < y and y >= x:\n        print("reachable")\n    return x',
            "undeclared effect console",
            id="satisfiable-compound-guard",
        ),
        pytest.param(
            "    if -2 <= y <= 2:\n        return (x, 5)[y]\n    return 0",
            "IndexError",
            id="chained-right-endpoint-is-out-of-bounds",
        ),
        pytest.param(
            "    if y < 0 and y >= 2:\n        return 0\n    return (x, 5)[y]",
            "IndexError",
            id="out-of-range-rejection-never-runs",
        ),
        pytest.param(
            "    return x // y if y == 0 else 0",
            "ZeroDivisionError",
            id="conditional-division-with-zero",
        ),
        pytest.param(
            "    if y != 0 or x // y > 100:\n        return 1\n    return 0",
            "ZeroDivisionError",
            id="or-evaluates-divisor-at-zero",
        ),
        pytest.param(
            "    if y == 0 and x % y == 0:\n        return 1\n    return 0",
            "ZeroDivisionError",
            id="and-evaluates-divisor-at-zero",
        ),
        pytest.param(
            "    return x // (y * y - 1)",
            "ZeroDivisionError",
            id="square-offset-can-be-zero",
        ),
        pytest.param(
            '    if y * y <= 0:\n        print("reachable at zero")\n    return x',
            "undeclared effect console",
            id="square-can-equal-zero",
        ),
    ],
)
def test_lean_does_not_discard_reachable_or_unmodeled_behavior(body: str, diagnostic: str) -> None:
    result = diagnostics(fixture(body))
    if diagnostic == "unknown_function":
        assert any(diagnostic in str(item["message"]) for item in result)
    else:
        assert_rejected(result, diagnostic)


@pytest.mark.parametrize("comparison", ["<", "<="])
def test_ast_requires_unmodeled_branches_to_be_unreachable(comparison: str) -> None:
    values = ", ".join(map(str, range(17)))
    result = diagnostics(
        fixture(
            f"    if y * y {comparison} 0:\n"
            f"        values = [{values}]\n"
            "        print(len(values))\n"
            "    return x"
        )
    )
    if LEAN_ENABLED and comparison == "<":
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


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


@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_compound_integer_proofs_at_runtime(tmp_path: Path) -> None:
    source = """from efct import pure

@pure()
def score(value: int, index: int) -> int:
    if -2 <= index < 2 and value != 0:
        return (8, 9)[index] // value
    return 0
"""
    (tmp_path / "guarded_score.py").write_text(source, encoding="utf-8")
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            """from guarded_score import score
assert score(2, -2) == 4
assert score(-2, -1) == -5
assert score(2, 1) == 4
assert score(0, 0) == 0
assert score(2, 2) == 0
assert score(2, -(10**60)) == 0
""",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


AST_MODULE = '''"""An unrelated string with a Lean raw-string delimiter: "#."""
from efct import pure

_efct = pure()

@pure()
def guarded(x: int, y: int) -> bool:
    return y > 2 and x // (y - 2) > 100

@pure()
def quotient(x: int, y: int) -> int:
    return x // (y if y != 0 else 1)
'''


@pytest.mark.parametrize(
    ("return_type", "body", "safe"),
    [
        ("bool", "return y > 2 and x // (y - 2) > 100", True),
        ("int", "return x // (y if y != 0 else 1)", True),
        ("int", "return x % (y if y != 0 else -1)", True),
        ("bool", "return y > 2 and x // (y - 2 if y > 2 else 0) > 100", True),
        ("int", "if y <= 0:\n        return 0\n    return x // (y if y > 0 else 0)", True),
        ("bool", "return y >= 2 and x // (y - 2) > 100", False),
        ("int", "return x // (y if y == 0 else 1)", False),
        ("int", "return x % (y if y == 0 else -1)", False),
    ],
)
def test_ast_function_proof_respects_control_flow(return_type: str, body: str, safe: bool) -> None:
    source = f"""from efct import pure

@pure()
def calculate(x: int, y: int) -> {return_type}:
    {body}
"""
    result = diagnostics(source)
    if safe and LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_proof_survives_project_lowering_and_verified_run(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    (tmp_path / "arithmetic.py").write_text(AST_MODULE, encoding="utf-8")
    app = tmp_path / "app.py"
    app.write_text(
        '''import efct
from arithmetic import guarded, quotient

_efct = efct.effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")

@efct.pure()
def compute() -> tuple[bool, int, int]:
    return (guarded(500, 2), quotient(7, -3), quotient(7, 0))

print(compute())
''',
        encoding="utf-8",
    )
    assert main(["run", str(app)]) == (0 if LEAN_ENABLED else 1)
    output = capsys.readouterr().out
    if LEAN_ENABLED:
        assert output == "(False, -3, 7)\n"
    else:
        assert "ZeroDivisionError" in output


@pytest.mark.parametrize(("boundary", "safe"), [("<", True), ("<=", False)])
def test_ast_extended_fixed_tuple_index(boundary: str, safe: bool) -> None:
    source = f"""from efct import pure

@pure()
def lookup(values: tuple[int, int], index: int) -> int:
    return values[index if index >= -len(values) and index {boundary} len(values) else 0]
"""
    result = diagnostics(source)
    if safe and LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "IndexError")


AST_CALLS = """from efct import partial, pure

@pure(partial.Raise(ZeroDivisionError))
def divide(x: int, y: int) -> int:
    return x // y

@pure()
def calculate(x: int, y: int) -> int:
    return divide(x, y if y != 0 else 1)
"""


def test_ast_extended_specializes_same_module_calls() -> None:
    result = diagnostics(AST_CALLS)
    if LEAN_ENABLED:
        assert result == []
    else:
        assert any(
            item["function"] == "calculate" and "ZeroDivisionError" in str(item["message"])
            for item in result
        )
    unsafe = AST_CALLS.replace("y if y != 0 else 1", "y if y == 0 else 1")
    assert_rejected([item for item in diagnostics(unsafe) if item["function"] == "calculate"], "ZeroDivisionError")


def test_ast_extended_checks_even_unused_call_arguments() -> None:
    source = """from efct import pure

@pure()
def ignore(x: int) -> int:
    return 1

@pure()
def caller(y: int) -> int:
    return ignore(1 // y)
"""
    assert_rejected([item for item in diagnostics(source) if item["function"] == "caller"], "ZeroDivisionError")


@pytest.mark.parametrize(("upper", "safe"), [(0, True), (2, False)])
def test_ast_extended_proves_console_unreachable_through_call(upper: int, safe: bool) -> None:
    source = f"""from efct import pure

@pure()
def small(x: int) -> bool:
    return x <= {upper}

@pure()
def calculate(x: int) -> int:
    if x > 0 and small(x):
        print("console")
    return x
"""
    result = diagnostics(source)
    if safe and LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_ast_extended_call_proof_preserves_runtime_dependency_binding(tmp_path: Path) -> None:
    (tmp_path / "proved_calls.py").write_text(AST_CALLS, encoding="utf-8")
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            """import efct
import proved_calls

assert proved_calls.calculate(7, -3) == -3
assert proved_calls.calculate(7, 0) == 7
proved_calls.divide = lambda x, y: 0
try:
    proved_calls.calculate(7, 3)
except efct.EfctIntegrityError:
    pass
else:
    raise AssertionError("A whole-function proof must preserve runtime callee identity checks")
""",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


def diagnostics_with_external(
    source: str,
    name: str,
    parameters: list[str],
    returns: str,
    *,
    effects: list[str] | None = None,
    policy: str = "default",
) -> list[dict[str, object]]:
    envelope = json.loads(encode_source(source.encode("utf-8"), "fixture.py"))
    language = {key: value for key, value in envelope["language"].items() if key != "root"}
    project = {
        "protocol_version": 1,
        "language": language,
        "root": "fixture.py",
        "modules": [{"name": "__single__", "envelope": envelope}],
        "policy": policy,
        "external_symbols": [
            {
                "path": name,
                "parameters": parameters,
                "returns": returns,
                "effects": ["console"] if effects is None else effects,
                "trust": {"kind": "audited", "evidence": "fixture-binding"},
            }
        ],
    }
    return json.loads(_core.check_project(json.dumps(project).encode("utf-8")))


@pytest.mark.parametrize(
    ("import_line", "call"),
    [("from vendor import read as load", "load()"), ("import vendor as lib", "lib.read()")],
)
def test_ast_checks_registered_values_and_effects(import_line: str, call: str) -> None:
    result = diagnostics_with_external(
        f"""import efct
{import_line}

@efct.effects("file.read")
def calculate(numerator: int) -> int:
    try:
        data = {call}
    except ValueError:
        return 0
    value = data[0]
    return numerator // (value * value + 1)
""",
        "vendor.read",
        [],
        "tuple[int, str]",
        effects=["file.read", "raise:builtins.ValueError"],
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("safe", [True, False])
def test_ast_registers_subclass_handlers_for_external_exception_families(safe: bool) -> None:
    handler = "0" if safe else "1 // numerator"
    result = diagnostics_with_external(
        f"""import efct
from vendor import read

@efct.effects("file.read")
def calculate(numerator: int) -> int:
    try:
        value = read()
    except ZeroDivisionError:
        return {handler}
    except ArithmeticError:
        return 0
    return numerator // (value * value + 1)
""",
        "vendor.read",
        [],
        "int",
        effects=["file.read", "raise:builtins.ArithmeticError"],
    )
    if LEAN_ENABLED and safe:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("covered", [True, False])
def test_ast_checks_leaf_families_of_registered_external_groups(covered: bool) -> None:
    leaves = ", 'raise-group:builtins.TypeError'" if covered else ""
    result = diagnostics_with_external(
        f"""import efct
from vendor import read

@efct.effects("file.read", "raise-group:builtins.ValueError"{leaves})
def calculate() -> int:
    value = read()
    return 1 // (value * value + 1)
""",
        "vendor.read",
        [],
        "int",
        effects=["file.read", "raise-group:builtins.ValueError", "raise-group:builtins.TypeError"],
    )
    if LEAN_ENABLED and covered:
        assert result == []
    else:
        expected = "ZeroDivisionError" if covered else "TypeError"
        assert_rejected(result, expected)


def test_ast_keeps_external_trust_policy() -> None:
    result = diagnostics_with_external(
        """from efct import pure
from vendor import read

@pure()
def calculate() -> int:
    value = read()
    return 1 // (value * value + 1)
""",
        "vendor.read",
        [],
        "int",
        effects=[],
        policy="verified_only",
    )
    assert any(item["code"] == "P1302" for item in result)


def test_ast_does_not_replace_registered_api_override_with_standard_model() -> None:
    result = diagnostics_with_external(
        """import efct
from time import time_ns as timestamp

@efct.effects("clock")
def calculate() -> int:
    return timestamp()
""",
        "time.time_ns",
        [],
        "int",
    )
    assert_rejected(result, "undeclared effect console")


def test_ast_does_not_replace_project_module_with_standard_model(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    (tmp_path / "random.py").write_text(
        """import efct

_efct = efct.pure()

@efct.effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")
def randint(low: int, high: int) -> int:
    print(low, high)
    return low
""",
        encoding="utf-8",
    )
    (tmp_path / "caller.py").write_text(
        """import efct
from random import randint

_efct = efct.pure()

@efct.effects("random", "raise:builtins.ValueError")
def calculate() -> int:
    return randint(0, 1)
""",
        encoding="utf-8",
    )
    assert main(["check", str(tmp_path)]) == 1
    assert ("P1601" if LEAN_ENABLED else "undeclared effect console") in capsys.readouterr().out


def test_ast_extended_does_not_treat_external_len_as_builtin() -> None:
    result = diagnostics_with_external(
        """from efct import pure

@pure()
def caller(values: tuple[int, int], i: int) -> int:
    return values[i if i >= 0 and i < len(values) else 0]
""",
        "len",
        ["tuple[int, int]"],
        "int",
    )
    assert_rejected(result, "undeclared effect console")


def test_ast_extended_does_not_discharge_recursive_calls() -> None:
    source = """from efct import partial, pure

@pure(partial.Diverge())
def recurse(x: int) -> int:
    return recurse(x)

@pure()
def caller(x: int) -> int:
    return recurse(x)
"""
    assert_rejected(
        [item for item in diagnostics(source) if item["function"] == "caller"],
        "undeclared partial behavior diverge",
    )


@pytest.mark.parametrize("zero", [1, 0])
def test_ast_branch_bindings_and_augmented_assignment(zero: int) -> None:
    result = diagnostics(
        fixture(
            "    divisor: int\n"
            "    if y == 0:\n"
            f"        divisor = {zero - 1}\n"
            "    else:\n"
            "        divisor = y - 1\n"
            "    divisor += 1\n"
            "    return x // divisor"
        )
    )
    if LEAN_ENABLED and zero:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("limit", ["<", "<="])
def test_ast_comparison_chain_observes_assigned_index(limit: str) -> None:
    result = diagnostics(
        fixture(
            "    index = y + 1\n"
            f"    if -2 <= index {limit} 2:\n"
            "        return (x, 7)[index]\n"
            "    return 0"
        )
    )
    if LEAN_ENABLED and limit == "<":
        assert result == []
    else:
        assert_rejected(result, "IndexError")


@pytest.mark.parametrize("first_value", [1, 0])
def test_ast_fixed_tuple_for_loop_preserves_break_and_else(first_value: int) -> None:
    result = diagnostics(
        fixture(
            "    divisor = y\n"
            f"    for value in ({first_value}, 3):\n"
            "        if value == 3:\n"
            "            continue\n"
            "        if divisor == 0:\n"
            "            divisor = value\n"
            "            break\n"
            "    else:\n"
            "        divisor = 2\n"
            "    return x // divisor"
        )
    )
    if LEAN_ENABLED and first_value:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("step", [1, 0])
def test_ast_bounded_while_proves_exit_for_all_inputs(step: int) -> None:
    result = diagnostics(
        fixture(
            "    offset = 0\n"
            "    while offset < 2:\n"
            f"        offset += {step}\n"
            "    return x + offset"
        )
    )
    if LEAN_ENABLED and step:
        assert result == []
    else:
        assert_rejected(result, "diverge")


def test_ast_function_with_implicit_none_proves_unreachable_console() -> None:
    result = diagnostics(
        """from efct import pure

@pure()
def check(y: int) -> None:
    limit = y + 1
    if limit <= y:
        print("unreachable")
"""
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("recovery_divisor", ["y + 1", "y"])
def test_ast_exception_handler_knows_division_failed(recovery_divisor: str) -> None:
    result = diagnostics(
        fixture(
            "    try:\n"
            "        return x // y\n"
            "    except ZeroDivisionError:\n"
            f"        return x // ({recovery_divisor})"
        )
    )
    if LEAN_ENABLED and recovery_divisor == "y + 1":
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("message", ["expected", "unexpected"])
def test_ast_preserves_an_exception_instance_constructed_before_raise(message: str) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(cause: None) -> int:
    pending = ValueError({message!r})
    try:
        raise pending from cause
    except ValueError as caught:
        return 1 // (1 if str(caught) == 'expected' else 0)
"""
    )
    if LEAN_ENABLED and message == "expected":
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_resolves_exceptions_from_a_module_without_functions(tmp_path: Path) -> None:
    (tmp_path / "failure_types.py").write_text("class DataError(ValueError):\n    pass\n", encoding="utf-8")
    (tmp_path / "application.py").write_text(
        """from efct import partial, pure
from failure_types import DataError

@pure(partial.Raise(DataError))
def fail() -> None:
    raise DataError('data')

@pure()
def recover() -> str:
    try:
        fail()
    except ValueError as error:
        return str(error)
    return 'no exception'
""",
        encoding="utf-8",
    )
    result = subprocess.run(
        [sys.executable, "-c", "from application import recover; assert recover() == 'data'"],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


def test_ast_bare_raise_can_reraise_a_callers_exception() -> None:
    result = diagnostics(
        """import efct

@efct.pure(efct.partial.Raise(RuntimeError))
def reraise() -> None:
    try:
        pass
    finally:
        raise
"""
    )
    if LEAN_ENABLED:
        assert [(item["code"], item["function"]) for item in result] == [("P1601", "reraise")]
    else:
        assert result == []


@pytest.mark.parametrize("selector", ["IndexError", "ValueError"])
def test_ast_outer_suppression_handles_inner_setup_and_preserves_outer_target(selector: str) -> None:
    result = diagnostics(
        f"""import efct
from contextlib import suppress

@efct.pure()
def calculate() -> int:
    with suppress({selector}) as entered, suppress(()[0]):
        raise TypeError('body never entered')
    return 1 // (1 if entered is None else 0)
"""
    )
    if LEAN_ENABLED and selector == "IndexError":
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError" if selector == "IndexError" else "IndexError")


def test_ast_exception_handler_does_not_catch_other_exception_types() -> None:
    result = diagnostics(
        fixture(
            "    try:\n"
            "        return x // y\n"
            "    except IndexError:\n"
            "        return 0"
        )
    )
    assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("recovery", [1, 0])
def test_ast_try_retains_assignments_at_the_raising_statement(recovery: int) -> None:
    result = diagnostics(
        fixture(
            "    divisor = y\n"
            "    try:\n"
            "        if y == 0:\n"
            f"            divisor = {recovery}\n"
            "        quotient = x // y\n"
            "    except ArithmeticError:\n"
            "        return x // divisor\n"
            "    else:\n"
            "        return quotient"
        )
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("recovery", [1, 0])
def test_ast_finalizer_runs_after_handlers_and_before_later_code(recovery: int) -> None:
    result = diagnostics(
        fixture(
            "    divisor = y\n"
            "    try:\n"
            "        if y == 0:\n"
            "            raise ValueError()\n"
            "    except IndexError:\n"
            "        divisor = 0\n"
            "    except (ValueError, TypeError):\n"
            "        divisor = 0\n"
            "    finally:\n"
            "        if divisor == 0:\n"
            f"            divisor = {recovery}\n"
            "    return x // divisor"
        )
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("handler", ["except ZeroDivisionError:", "except Exception:"])
def test_ast_try_handlers_do_not_catch_its_else_clause(handler: str) -> None:
    result = diagnostics(
        fixture(
            f"    try:\n        pass\n    {handler}\n        return 0\n"
            "    else:\n        return x // y"
        )
    )
    assert_rejected(result, "ZeroDivisionError")


def test_ast_finalizer_does_not_re_evaluate_return_expressions() -> None:
    result = diagnostics(
        fixture(
            "    divisor = y\n"
            "    try:\n"
            "        return x // divisor\n"
            "    finally:\n"
            "        divisor = 1"
        )
    )
    assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("reraise", ["raise", "raise error"])
def test_ast_reraises_the_active_exception_after_a_nested_handler(reraise: str) -> None:
    result = diagnostics(
        fixture(
            "    try:\n"
            "        try:\n"
            "            if y == 0:\n"
            "                raise ValueError('zero')\n"
            "        except ValueError as error:\n"
            "            try:\n"
            "                raise IndexError()\n"
            "            except LookupError:\n"
            "                pass\n"
            f"            {reraise}\n"
            "    except ValueError:\n"
            "        return x // (y + 1)\n"
            "    return x"
        )
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_finalizer_runs_on_loop_break_and_continue() -> None:
    result = diagnostics(
        fixture(
            "    divisor = 0\n"
            "    for value in (1, 2):\n"
            "        try:\n"
            "            if y == 0:\n"
            "                break\n"
            "            continue\n"
            "        finally:\n"
            "            divisor = value\n"
            "    return x // divisor"
        )
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("guarded", [True, False])
def test_ast_models_both_normal_and_optimized_assertions(guarded: bool) -> None:
    divisor = "y if y != 0 else 1" if guarded else "y"
    result = diagnostics(
        fixture(
            "    try:\n"
            "        assert y != 0, 'zero'\n"
            "    except AssertionError:\n"
            "        return x // (y + 1)\n"
            f"    return x // ({divisor})"
        )
    )
    if LEAN_ENABLED and guarded:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("extra", [0, 1])
def test_ast_checks_indexing_for_arbitrary_range_lengths(extra: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def check(values: tuple[int, ...]) -> None:
    for index in range(len(values) + {extra}):
        values[index]
"""
    )
    if LEAN_ENABLED and extra == 0:
        assert result == []
    else:
        assert_rejected(result, "IndexError")


@pytest.mark.parametrize("divisor_offset", [2, 3])
def test_ast_local_list_mutation_updates_live_aliases(divisor_offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(x: int) -> int:
    values = [2]
    alias = values
    alias.append(1)
    values = [10]
    return x // (sum(alias) - {divisor_offset}) + len(values)
"""
    )
    if LEAN_ENABLED and divisor_offset == 2:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_does_not_discard_a_list_update_in_an_unbounded_loop() -> None:
    result = diagnostics(
        """from efct import pure

@pure()
def calculate(x: int, count: int) -> int:
    values = [1]
    alias = values
    for index in range(count):
        alias.append(index)
    return x // (len(values) - 2)
"""
    )
    assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [0, 1])
@pytest.mark.parametrize("loop", ["for item in range(count):", "while count > 0:"])
def test_ast_checks_list_aliases_across_variable_length_iterations(offset: int, loop: str) -> None:
    remaining = "        count -= 1\n" if loop.startswith("while") else ""
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(x: int, count: int) -> int:
    values = [1]
    alias = values
    total = 0
    {loop}
        before = len(values)
        alias.append(x)
        total += x // (len(values) - before - {offset})
{remaining}    return total
"""
    )
    if LEAN_ENABLED and offset == 0:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [0, 1])
@pytest.mark.parametrize("loop", ["for item in range(count):", "while count > 0:"])
def test_ast_carries_booleans_and_strings_through_loops(offset: int, loop: str) -> None:
    decrement = "        count -= 1\n" if loop.startswith("while") else ""
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    enabled = False
    text = ""
    {loop}
        before = len(text)
        text += "a"
        divisor = len(text) - before + (0 if enabled else 1)
        1 // (divisor - {offset})
        enabled = True
{decrement}    return 0
"""
    )
    if LEAN_ENABLED and offset == 0:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [1, 0])
def test_ast_break_keeps_updated_state_and_skips_loop_else(offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    divisor = count - count
    for index in range(count):
        if index >= 0:
            divisor = index - index + {offset}
            break
    else:
        divisor = count - count + 1
    return 1 // divisor
"""
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [1, 0])
def test_ast_returns_early_from_ranked_while(offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    while count > 0:
        if count > 1:
            count -= 1
            continue
        return 1 // (count - 1 + {offset})
    else:
        return 1
"""
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("recovery", [0, 1])
@pytest.mark.parametrize("loop", ["for item in range(count):", "while count > 0:"])
def test_ast_handler_observes_current_iteration_assignments(recovery: int, loop: str) -> None:
    decrement = "            count -= 1\n" if loop.startswith("while") else ""
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(denominator: int, count: int) -> int:
    divisor = 0
    try:
        {loop}
            divisor = denominator + {recovery}
            1 // denominator
{decrement}    except ZeroDivisionError:
        return 1 // divisor
    return 0
"""
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("recovery", [0, 1])
def test_ast_handler_catches_a_ranked_while_guard_failure(recovery: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(divisor: int, count: int) -> int:
    try:
        while count > 0 and 1 // divisor != 0:
            count -= 1
    except ZeroDivisionError:
        return 1 // (divisor + {recovery})
    return 0
"""
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("recovery", [0, 1])
def test_ast_ranked_loop_return_runs_the_enclosing_finalizer(recovery: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    divisor = 1
    try:
        while count > 0:
            if count == 1:
                divisor = count - 1 + {recovery}
                return count
            count -= 1
        else:
            divisor = 1
    finally:
        1 // divisor
    return 0
"""
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_checks_construction_and_field_reads_of_frozen_records(adjustment: int) -> None:
    result = diagnostics(
        f"""from dataclasses import dataclass

import efct

@efct.pure
@dataclass(frozen=True, slots=True)
class Point:
    x: int
    y: int

@efct.pure()
def calculate(point: Point) -> Point:
    square = point.y * point.y
    return Point(point.x // (square + {adjustment}), point.y)
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_checks_both_result_pattern_branches(adjustment: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(result: efct.Result[int, str]) -> int:
    match result:
        case efct.Ok():
            value = result.value
            return value // (value * value + {adjustment})
        case efct.Err(_):
            return 0

@efct.pure()
def wrap(value: int) -> int:
    return calculate(efct.Ok(value))
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_models_certified_pure_callbacks(adjustment: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(callback: efct.PureCallable[[int], int], value: int) -> int:
    selected = callback
    divisor = selected(value)
    return 1 // (divisor * divisor + {adjustment})
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_specializes_effect_generic_calls_with_a_pure_callback(adjustment: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.effects
def apply[E: efct.EffectSet](callback: efct.EffectCallable[[int], int, E], value: int) -> int:
    return callback(value)

@efct.pure()
def square(value: int) -> int:
    return value * value + {adjustment}

@efct.pure()
def calculate(value: int) -> int:
    return 1 // apply(square, value)
"""
    )
    if LEAN_ENABLED:
        assert [(item["code"], item["function"]) for item in result] == (
            [] if adjustment == 1 else [("P1601", "calculate")]
        )
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("same_argument", [True, False])
def test_ast_models_repeat_calls_to_scalar_pure_callbacks(same_argument: bool) -> None:
    argument = "text" if same_argument else 'text + "x"'
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(test: efct.PureCallable[[str], bool], text: str, divisor: int) -> int:
    if test(text) and not test({argument}):
        return 1 // divisor
    return 0
"""
    )
    if LEAN_ENABLED and same_argument:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("suffix", ["x", ""])
def test_ast_specializes_scalar_callbacks_in_effect_generic_calls(suffix: str) -> None:
    result = diagnostics(
        f"""import efct

@efct.effects
def apply[E: efct.EffectSet](callback: efct.EffectCallable[[str], str, E], value: str) -> str:
    return callback(value)

@efct.pure()
def extend(value: str) -> str:
    return value + "{suffix}"

@efct.pure()
def calculate(value: str) -> int:
    return 1 // (len(apply(extend, value)) - len(value))
"""
    )
    if LEAN_ENABLED:
        assert [(item["code"], item["function"]) for item in result] == (
            [] if suffix else [("P1601", "calculate")]
        )
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("contract", ['effects("clock")', "pure()"])
def test_ast_checks_a_concrete_callback_effect_after_generic_specialization(contract: str) -> None:
    result = diagnostics(
        f"""import efct
from time import time_ns

@efct.effects
def invoke[E: efct.EffectSet](callback: efct.EffectCallable[[int], int, E], number: int) -> int:
    return callback(number)

@efct.effects('clock')
def read(number: int) -> int:
    return time_ns() + number

@efct.{contract}
def calculate(number: int) -> int:
    return invoke(read, number)
"""
    )
    if contract == 'effects("clock")':
        assert result == []
    elif LEAN_ENABLED:
        assert [(item["code"], item["function"]) for item in result] == [("P1601", "calculate")]
    else:
        assert_rejected(result, "undeclared effect clock")


@pytest.mark.parametrize("offset", [1, 0])
def test_ast_checks_structured_callback_inputs_and_outputs(offset: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(
    callback: efct.PureCallable[[tuple[int, str]], tuple[int, str]],
    data: tuple[int, str],
) -> int:
    output = callback(data)
    value = output[0]
    return 1 // (value * value + {offset})
"""
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_checks_bodies_that_call_pure_string_methods(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(text: str) -> int:
    length = len(text.strip().lower())
    return 1 // (length * length + {adjustment})
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("expected", ["known", "other"])
def test_ast_checks_the_message_of_a_caught_exception(expected: str) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(value: int) -> int:
    try:
        raise ValueError("known")
    except ValueError as error:
        if str(error) == "{expected}":
            return value
    print("unexpected message")
    return value
"""
    )
    if LEAN_ENABLED and expected == "known":
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("element", [1, 2])
def test_ast_compares_frozen_sets_by_membership(element: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(x: int) -> int:
    first = frozenset((x, x + {element}))
    second = frozenset((x + 1, x, x))
    if first != second:
        print("different members")
    return x
"""
    )
    if LEAN_ENABLED and element == 1:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("recovery", [1, 0])
def test_ast_preserves_duplicate_frozen_map_key_flow(recovery: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(x: int, divisor: int, key: str) -> int:
    value = divisor
    try:
        efct.FrozenMap(((key, 1), (key, 2)))
    except ValueError:
        if value == 0:
            value = {recovery}
    return x // value
"""
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_checks_symbolic_frozen_map_lookup(adjustment: int) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure()
def calculate(mapping: efct.FrozenMap[str, int], key: str) -> int:
    try:
        value = mapping[key]
    except LookupError:
        value = 0
    return 1 // (value * value + {adjustment})
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, -1])
def test_ast_checks_calls_with_optional_inputs_and_returns(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def keep(value: int | None) -> int | None:
    return value

@pure()
def calculate(x: int, value: int | None) -> int | None:
    if x < 0:
        return keep(value)
    offset = x + 1
    return x // (offset * offset + ({adjustment}))
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("comparison", ["<=", "<"])
def test_ast_checks_the_body_against_declared_raises(comparison: str) -> None:
    result = diagnostics(
        f"""from efct import partial, pure

@pure(partial.Raise(ValueError))
def calculate(x: int, divisor: int) -> int:
    if divisor {comparison} 0:
        raise ValueError("nonpositive divisor")
    return x // divisor
"""
    )
    if LEAN_ENABLED and comparison == "<=":
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("declared", ["ConfigError", "TypeError"])
def test_ast_can_prove_no_fallthrough_with_a_declared_custom_exception(declared: str) -> None:
    result = diagnostics(
        f"""from efct import partial, pure

class ConfigError(ValueError):
    pass

class MissingConfig(ConfigError):
    pass

@pure(partial.Raise({declared}))
def calculate(number: int) -> int:
    if number * number >= 0:
        raise MissingConfig("missing")
"""
    )
    if LEAN_ENABLED and declared == "ConfigError":
        assert result == []
    else:
        assert_rejected(result, "path that does not return a value")


def test_ast_declared_raise_is_still_visible_to_callers() -> None:
    result = diagnostics(
        """from efct import partial, pure

@pure(partial.RaiseGroup(ValueError))
def calculate(x: int, divisor: int) -> int:
    if divisor <= 0:
        raise ExceptionGroup("nonpositive divisor", (ValueError(),))
    return x // divisor

@pure()
def caller(x: int, divisor: int) -> int:
    return calculate(x, divisor)
"""
    )
    if LEAN_ENABLED:
        assert [(item["code"], item["function"]) for item in result] == [("P1601", "caller")]
    else:
        assert any(
            item["function"] == "calculate" and "ZeroDivisionError" in str(item["message"])
            for item in result
        )


@pytest.mark.parametrize("divisor", [2, 0])
def test_ast_proves_module_initialization_from_top_level_expressions(divisor: int) -> None:
    result = diagnostics(
        f"""import efct

_efct = efct.pure()

DENOMINATOR: int = {divisor}

@efct.pure(efct.partial.Raise(ZeroDivisionError))
def divide(value: int) -> int:
    return 10 // value

divide(DENOMINATOR)
"""
    )
    if LEAN_ENABLED and divisor == 2:
        assert result == []
    else:
        assert_rejected([item for item in result if item["function"] == "<module>"], "ZeroDivisionError")


@pytest.mark.parametrize("divisor", [2, 0])
def test_ast_checks_the_initializer_of_a_project_import(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], divisor: int
) -> None:
    (tmp_path / "dependency.py").write_text(
        f"""import efct

_efct = efct.pure(efct.partial.Raise(ZeroDivisionError))

@efct.pure(efct.partial.Raise(ZeroDivisionError))
def divide(value: int) -> int:
    return 10 // value

divide({divisor})
""",
        encoding="utf-8",
    )
    (tmp_path / "entry.py").write_text(
        'import efct\nimport dependency\n\n_efct = efct.pure()\n',
        encoding="utf-8",
    )
    expected = 0 if LEAN_ENABLED and divisor == 2 else 1
    assert main(["check", str(tmp_path)]) == expected
    if expected:
        expected = "P1601" if LEAN_ENABLED else "Module initialization contains undeclared partial behavior"
        assert expected in capsys.readouterr().out


@pytest.mark.parametrize("include_value_error", [True, False])
def test_ast_checks_the_bound_for_a_sequence_of_console_calls(include_value_error: bool) -> None:
    extra = ', "raise:builtins.ValueError"' if include_value_error else ""
    body = "\n".join(f"    print({index})" for index in range(6))
    result = diagnostics(
        f"""import efct

@efct.effects("console", "raise:builtins.OSError"{extra})
def report() -> None:
{body}
"""
    )
    if include_value_error:
        assert result == []
    else:
        assert_rejected(result, "ValueError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_checks_normal_and_exceptional_console_outcomes(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import effects

@effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")
def calculate(value: int) -> int:
    print(value)
    divisor = value * value + {adjustment}
    return 1 // divisor
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, 0])
def test_ast_keeps_responses_to_repeated_console_calls_independent(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import effects

@effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")
def emit(value: int) -> None:
    print(value)

@effects("console")
def calculate(value: int) -> int:
    try:
        emit(value)
    except (OSError, ValueError):
        return 0
    try:
        emit(value)
    except (OSError, ValueError):
        divisor = value * value + {adjustment}
        return 1 // divisor
    return 0
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [0, -1])
def test_ast_checks_divergence_and_the_effects_before_it(offset: int) -> None:
    result = diagnostics(
        f"""from efct import partial, pure

@pure(partial.Diverge())
def calculate(value: int) -> None:
    divisor = value + ({offset})
    if value <= 0:
        return None
    1 // divisor
    while True:
        pass
"""
    )
    if LEAN_ENABLED and offset == 0:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("step", [1, 0, -1])
def test_ast_checks_progress_across_mutual_recursion(step: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def even(value: int) -> int:
    if value <= 0:
        return 1
    return odd(value)

@pure()
def odd(value: int) -> int:
    if value <= 0:
        return 0
    return even(value - ({step}))
"""
    )
    if LEAN_ENABLED and step == 1:
        assert result == []
    else:
        assert_rejected(result, "diverge")


@pytest.mark.parametrize("offset", [0, -1])
def test_ast_checks_exceptions_across_mutual_recursion(offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def left(value: int) -> int:
    if value <= 0:
        return 0
    return 1 // (value + ({offset})) + right(value - 1)

@pure()
def right(value: int) -> int:
    if value <= 0:
        return 0
    return left(value)
"""
    )
    if LEAN_ENABLED and offset == 0:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("step", [3, -3])
def test_ast_proves_while_progress_for_unbounded_integer_inputs(step: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    total = 0
    while count > 0:
        total += count
        count -= ({step})
    return total
"""
    )
    if LEAN_ENABLED and step == 3:
        assert result == []
    else:
        assert_rejected(result, "diverge")


@pytest.mark.parametrize("extra", [0, 1])
def test_ast_carries_integer_locals_through_a_variable_length_loop(extra: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def sum_values(values: tuple[int, ...]) -> int:
    total = 0
    for index in range(len(values) + {extra}):
        total += values[index]
    return total
"""
    )
    if LEAN_ENABLED and extra == 0:
        assert result == []
    else:
        assert_rejected(result, "IndexError")


@pytest.mark.parametrize("step", [3, -3])
def test_ast_proves_recursion_with_a_computed_guard(step: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(total: int, count: int) -> int:
    if count + 1 <= 1:
        return total
    return calculate(total + count, count - ({step}))
"""
    )
    if LEAN_ENABLED and step == 3:
        assert result == []
    else:
        assert_rejected(result, "diverge")


@pytest.mark.parametrize("adjustment", [0, -1])
def test_ast_checks_recursive_progress_and_division_together(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> int:
    divisor = count + ({adjustment})
    if count <= 0:
        return 0
    return (count // divisor) + calculate(count - 1)
"""
    )
    if LEAN_ENABLED and adjustment == 0:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("offset", [0, 1])
@pytest.mark.parametrize(("kind", "value"), [("bool", "True"), ("None", "None")])
def test_ast_checks_recursive_functions_with_non_integer_results(kind: str, value: str, offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(count: int) -> {kind}:
    if count <= 0:
        return {value}
    1 // (count - 1 + {offset})
    return calculate(count - 1)
"""
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_proves_termination_of_mutually_recursive_boolean_functions() -> None:
    result = diagnostics(
        """from efct import pure

@pure()
def even(count: int) -> bool:
    if count <= 0:
        return True
    return odd(count - 1)

@pure()
def odd(count: int) -> bool:
    if count <= 0:
        return False
    return even(count - 1)
"""
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "diverge")


@pytest.mark.parametrize("recovery", [1, 0])
def test_ast_suppression_keeps_assignments_before_an_exception(recovery: int) -> None:
    result = diagnostics(
        f"""from contextlib import suppress

from efct import pure

@pure()
def calculate(x: int, y: int) -> int:
    divisor = y
    with suppress(ArithmeticError):
        if y == 0:
            divisor = {recovery}
        x // y
    return x // divisor
"""
    )
    if LEAN_ENABLED and recovery == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("selector", ["ConfigError", "TypeError"])
def test_ast_resolves_custom_exception_inheritance(selector: str) -> None:
    result = diagnostics(
        f"""from efct import pure

class ConfigError(ValueError):
    pass

class MissingConfig(ConfigError):
    pass

@pure()
def calculate(x: int, y: int) -> int:
    divisor = y
    try:
        if y == 0:
            divisor = 1
            raise MissingConfig("missing")
    except {selector}:
        pass
    return x // divisor
"""
    )
    if LEAN_ENABLED and selector == "ConfigError":
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("adjustment", [1, -1])
def test_ast_except_star_matches_nested_leaves(adjustment: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(x: int, y: int) -> int:
    offset = y
    try:
        raise ExceptionGroup(
            "outer", (ValueError("value"), ExceptionGroup("inner", (TypeError("type"),)))
        )
    except* ValueError:
        offset += 1
    except* TypeError:
        pass
    return x // (offset * offset + ({adjustment}))
"""
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("suppressed", ["ValueError", "TypeError"])
def test_ast_suppress_subtracts_only_matching_group_leaves(suppressed: str) -> None:
    result = diagnostics(
        f"""from contextlib import suppress

from efct import pure

@pure()
def calculate(x: int) -> int:
    divisor = 0
    try:
        with suppress({suppressed}):
            raise ExceptionGroup("errors", (ValueError("value"), TypeError("type")))
    except* TypeError:
        divisor = 1
    return x // divisor
"""
    )
    if LEAN_ENABLED and suppressed == "ValueError":
        assert result == []
    else:
        assert result


@pytest.mark.parametrize("offset", [-1, 1])
def test_ast_checks_each_element_of_a_variadic_tuple_loop(offset: int) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def check(values: tuple[int, ...]) -> None:
    for value in values:
        if value + ({offset}) <= value:
            print("possible")
"""
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("offset", [0, 1])
def test_ast_variable_length_loop_tracks_an_initialized_target_binding(offset: int) -> None:
    result = diagnostics(
        fixture(
            "    divisor = 1\n"
            "    for divisor in range(y):\n"
            "        pass\n"
            f"    return x // (divisor * divisor + {offset})"
        )
    )
    if LEAN_ENABLED and offset == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


def test_ast_does_not_model_an_external_range_as_the_builtin() -> None:
    result = diagnostics_with_external(
        """from efct import pure

@pure()
def check(n: int) -> None:
    for value in range(n):
        pass
""",
        "range",
        ["int"],
        "tuple[int, int]",
    )
    assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("optimization", [[], ["-O"]], ids=["normal", "optimized"])
@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_ast_exception_finalizer_executes_in_both_python_modes(
    tmp_path: Path, optimization: list[str]
) -> None:
    (tmp_path / "recovery.py").write_text(
        fixture(
            "    divisor = y\n"
            "    try:\n"
            "        assert y != 0\n"
            "        return x // (divisor if divisor != 0 else 1)\n"
            "    except AssertionError:\n"
            "        return x // (y + 1)\n"
            "    finally:\n"
            "        divisor = 0"
        ),
        encoding="utf-8",
    )
    result = subprocess.run(
        [
            sys.executable,
            *optimization,
            "-c",
            "from recovery import calculate\n"
            "if (calculate(7, -3), calculate(7, 0)) != (-3, 7):\n"
            "    raise RuntimeError('unexpected return through finally')\n",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


def test_ast_finally_return_does_not_hide_console_effects() -> None:
    result = diagnostics(
        fixture("    try:\n        print(x)\n    finally:\n        return 0")
    )
    assert_rejected(result, "undeclared effect console")


def test_ast_exception_handler_knows_tuple_index_was_out_of_bounds() -> None:
    result = diagnostics(
        fixture(
            "    try:\n"
            "        return (x, 5)[y]\n"
            "    except IndexError:\n"
            "        if -2 <= y < 2:\n"
            '            print("unreachable")\n'
            "        return 0"
        )
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_ast_exception_handler_executes_verified_python(tmp_path: Path) -> None:
    (tmp_path / "caught.py").write_text(
        fixture(
            "    try:\n"
            "        return x // y\n"
            "    except ZeroDivisionError:\n"
            "        return x // (y + 1)"
        ),
        encoding="utf-8",
    )
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            "from caught import calculate; assert calculate(7, -3) == -3; assert calculate(7, 0) == 7",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize(("kind", "suffix", "size"), [("str", '"界"', 1), ("bytes", r'b"\x00\xff"', 2)])
@pytest.mark.parametrize("safe", [True, False])
def test_ast_immutable_sequences_use_cpython_lengths(
    kind: str, suffix: str, size: int, safe: bool
) -> None:
    adjustment = 0 if safe else size
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(data: {kind}, numerator: int) -> int:
    before = len(data)
    data += {suffix}
    return numerator // (len(data) - before - {adjustment})
"""
    )
    if LEAN_ENABLED and safe:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize(("kind", "left", "right"), [("str", '"界"', '"😀"'), ("bytes", r'b"\x00"', r'b"\xff"')])
def test_ast_immutable_sequences_compare_prefixes(kind: str, left: str, right: str) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def calculate(data: {kind}) -> {kind}:
    if {left} + data >= {right} + data:
        print("unreachable")
    return data
"""
    )
    if LEAN_ENABLED:
        assert result == []
    else:
        assert_rejected(result, "undeclared effect console")


@pytest.mark.parametrize("endpoint", ["<", "<="])
@pytest.mark.parametrize(("element", "fallback"), [("int", "0"), ("str", '""')])
def test_ast_variadic_tuple_bounds_with_empty_and_negative_indices(
    endpoint: str, element: str, fallback: str
) -> None:
    result = diagnostics(
        f"""from efct import pure

@pure()
def lookup(values: tuple[{element}, ...], index: int) -> {element}:
    if -len(values) <= index {endpoint} len(values):
        return values[index]
    return {fallback}
"""
    )
    if LEAN_ENABLED and endpoint == "<":
        assert result == []
    else:
        assert_rejected(result, "IndexError")


@pytest.mark.skipif(not LEAN_ENABLED, reason="requires the Lean-enabled extension")
def test_ast_variadic_tuple_runtime_matches_signed_offsets(tmp_path: Path) -> None:
    (tmp_path / "tuple_fixture.py").write_text(
        """from efct import pure

@pure()
def lookup(values: tuple[int, ...], index: int) -> int:
    if -len(values) <= index < len(values):
        return values[index]
    return 0
""",
        encoding="utf-8",
    )
    result = subprocess.run(
        [
            sys.executable,
            "-c",
            """from tuple_fixture import lookup

assert lookup((), 0) == 0
assert lookup((10, 20), -2) == 10
assert lookup((10, 20), -1) == 20
assert lookup((10, 20), 2) == 0
""",
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=30,
    )
    assert result.returncode == 0, result.stderr


@pytest.mark.parametrize("adjustment", [1, -1])
def test_ast_proves_nonzero_square_formed_by_local_assignment(adjustment: int) -> None:
    result = diagnostics(
        fixture(
            "    offset = y + 1\n"
            f"    return x // (offset * offset + ({adjustment}))"
        )
    )
    if LEAN_ENABLED and adjustment == 1:
        assert result == []
    else:
        assert_rejected(result, "ZeroDivisionError")


@pytest.mark.parametrize("alias", ["from arithmetic import divide as quotient", "import arithmetic as lib"])
@pytest.mark.parametrize("safe", [True, False])
def test_ast_specializes_imported_project_calls(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], alias: str, safe: bool
) -> None:
    (tmp_path / "arithmetic.py").write_text(
        """import efct

_efct = efct.pure()

@efct.pure(efct.partial.Raise(ZeroDivisionError))
def divide(x: int, y: int) -> int:
    return x // y
""",
        encoding="utf-8",
    )
    callee = "quotient" if alias.startswith("from") else "lib.divide"
    op = "!=" if safe else "=="
    (tmp_path / "caller.py").write_text(
        f"""import efct
{alias}

_efct = efct.pure()

@efct.pure()
def calculate(x: int, y: int) -> int:
    return {callee}(x, y if y {op} 0 else 1)
""",
        encoding="utf-8",
    )
    assert main(["check", str(tmp_path)]) == (0 if LEAN_ENABLED and safe else 1)
    report = capsys.readouterr().out
    if LEAN_ENABLED and safe:
        runner = tmp_path / "runner.py"
        runner.write_text(
            """import efct
from caller import calculate

_efct = efct.effects("console", "raise:builtins.OSError", "raise:builtins.ValueError")

print(calculate(7, -3), calculate(7, 0))
""",
            encoding="utf-8",
        )
        assert main(["run", str(runner)]) == 0
        assert capsys.readouterr().out == "-3 7\n"
    else:
        assert ("P1601" if LEAN_ENABLED else "ZeroDivisionError") in report


@pytest.mark.parametrize("exception", ["ValueError", "TypeError"])
def test_ast_divergent_recursion_checks_every_escape(exception: str) -> None:
    result = diagnostics(
        f"""import efct

@efct.pure(efct.partial.Diverge(), efct.partial.Raise(ValueError))
def countdown(value: int) -> int:
    if value == 0:
        raise {exception}("at the bottom")
    return countdown(value - 1)
"""
    )
    if exception == "ValueError":
        assert result == []
    elif LEAN_ENABLED:
        assert_lean_unproved(result, "countdown")
    else:
        assert_rejected(result, "TypeError")


def test_ast_recursion_divergence_does_not_hide_an_exception_reached_deeper() -> None:
    result = diagnostics(
        """import efct

@efct.pure(efct.partial.Diverge(), efct.partial.Raise(ValueError))
def countdown(value: int) -> int:
    if value == -8:
        raise ValueError("reached after several recursive calls")
    return countdown(value - 1)

@efct.pure(efct.partial.Diverge())
def run() -> int:
    return countdown(0)
"""
    )
    if LEAN_ENABLED:
        assert_lean_unproved(result, "run")
    else:
        assert_rejected(result, "ValueError")
