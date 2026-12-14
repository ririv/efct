# Experimental Lean effect backend

This is a development-only proof of concept, not a production security
boundary or a complete formalization of Python. Normal builds retain the
existing static verifier and require no Lean installation.

## Scope

For a Python if condition whose truth is unknown to the static analyzer,
the backend attempts to prove the condition or its negation universally
over exact integer locals. It translates only a closed expression fragment:
integer literals, local names, unary plus/minus, addition, subtraction,
multiplication and single integer comparisons. Lean's built-in omega
tactic primarily handles linear arithmetic; unsupported/nonlinear goals
remain unknown. No user-provided Lean scripts or hypotheses are accepted.

The condition and both branches are still checked by the existing analyzer.
A proved truth value uses the existing unreachable-branch effect and control
flow handling. The condition's own effects are never removed. If Lean cannot
prove a goal, is absent, fails to start, times out or reports unexpected
axioms/output, the original conservative analysis is used.

For example, on a Lean-enabled build this should pass:

```python
from efct import pure

@pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        print("unreachable")
    return x * 2
```

Replacing the condition with x > 0 must still be rejected.

## Build and test

Use an independently trusted, locally installed Lean 4 toolchain. Do not
point the setting at an elan shim or an executable supplied by the project
under verification. The path must be absolute and refer to the actual Lean
binary, typically in the installed toolchain's bin directory.

```sh
# Set an explicit trusted path at build time, not at verification time.
export EFCT_EXPERIMENTAL_LEAN_BIN=/absolute/path/to/toolchain/bin/lean
"$EFCT_EXPERIMENTAL_LEAN_BIN" --version
cargo test -p efct-language-python lean_guard

# From a Python 3.13/3.14 development environment with maturin installed:
maturin develop
EFCT_TEST_LEAN=1 python -m pytest tests/integration/analyzer/test_lean_guard.py

# Restore the default static-only build:
unset EFCT_EXPERIMENTAL_LEAN_BIN
cargo test -p efct-language-python
maturin develop
```

The Rust unit test exercises the actual Lean binary when configured; without
it, the default fallback is tested. EFCT_TEST_LEAN only selects Python test
cases and cannot enable the proof backend in a prebuilt extension.

## Trust model and remaining work

The configured Lean executable, its installed libraries, OS/process
environment and Rust source-to-proposition translation are trusted. The
compiler's exit status and a conservative audit of the fixed theorem's
axiom report are checked; sorryAx and unexpected output are rejected.
Generated scripts contain only validated integer literals, fresh binder
names and fixed operators/tactics. The environment is cleared and the
process has a time limit. This is not a sandbox.

The build path is fixed, but toolchain contents/version are not yet pinned
by an integrity manifest and the binary/library installation must be kept
immutable by the operator. There is no proof replay/cache, receipt binding
or per-project isolation yet. Before enabling this by default or shipping
a Lean-enabled binary, implement toolchain identity and integrity checks,
independent proof auditing, resource limits/isolation, and certificate
integration. Do not use this experiment as a security boundary.

Next: structured proof obligations, nonzero and bounds proofs, a cache
bound to the semantic model and toolchain, and a shared backend interface
for Python and ECMAScript. Keep unknown results fail-closed.
