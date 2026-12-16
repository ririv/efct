"""Shared assertions for the two independently built Python verifiers."""

import os
from collections.abc import Mapping, Sequence

LEAN_ENABLED = os.environ.get("EFCT_TEST_LEAN") == "1"
LEAN_UNPROVED = "Lean did not produce a checked proof of the Python body contract"


def assert_lean_unproved(
    diagnostics: Sequence[Mapping[str, object]], *functions: str
) -> None:
    assert [
        (item["code"], item["function"], item["severity"], item["message"])
        for item in diagnostics
    ] == [("P1601", function, "Error", LEAN_UNPROVED) for function in functions]
