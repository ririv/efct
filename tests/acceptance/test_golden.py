import json
from pathlib import Path

import pytest
from efct import _core
from efct.frontend import encode_source

from tests.proof_backend import LEAN_ENABLED, LEAN_UNPROVED

_TEST_ROOT = Path(__file__).parent
_REJECTED_ROOT = _TEST_ROOT / "rejected"
_GOLDEN_ROOT = _TEST_ROOT / "golden"
_REJECTED_SOURCES = tuple(sorted(_REJECTED_ROOT.rglob("*.py")))
_LEAN_GOLDEN = json.loads((_TEST_ROOT / "golden_lean.json").read_text(encoding="utf-8"))
_SPAN_FIELDS = ("start_line", "start_utf8_byte", "end_line", "end_utf8_byte")


def test_each_rejected_example_has_exactly_one_mirrored_golden_file() -> None:
    source_keys = {
        path.relative_to(_REJECTED_ROOT).with_suffix(".json")
        for path in _REJECTED_SOURCES
    }
    golden_keys = {
        path.relative_to(_GOLDEN_ROOT) for path in _GOLDEN_ROOT.rglob("*.json")
    }

    assert golden_keys == source_keys
    assert _LEAN_GOLDEN.keys() <= {key.with_suffix(".py").as_posix() for key in source_keys}


@pytest.mark.parametrize(
    "source_path",
    _REJECTED_SOURCES,
    ids=lambda path: str(path.relative_to(_REJECTED_ROOT)),
)
def test_rejection_diagnostics_remain_stable(source_path: Path) -> None:
    relative_path = source_path.relative_to(_REJECTED_ROOT)
    expected_path = (_GOLDEN_ROOT / relative_path).with_suffix(".json")
    actual = json.loads(
        _core.check_ast(
            encode_source(source_path.read_bytes(), relative_path.as_posix())
        )
    )
    if LEAN_ENABLED and relative_path.as_posix() in _LEAN_GOLDEN:
        expected = [
            {
                "code": "P1601",
                "severity": "Error",
                "filename": relative_path.as_posix(),
                "span": dict(zip(_SPAN_FIELDS, span, strict=True)),
                "function": function,
                "message": LEAN_UNPROVED,
                "trace": [],
                "suggestion": None,
            }
            for function, *span in _LEAN_GOLDEN[relative_path.as_posix()]
        ]
    else:
        expected = json.loads(expected_path.read_text(encoding="utf-8"))

    assert actual == expected
