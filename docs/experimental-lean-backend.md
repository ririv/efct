# Experimental Lean backend for Python

Efct can use Lean 4 to refine its Rust static analysis of exact integer
operations in Python. This is an experimental build option on Unix. The
standard Python and npm packages use the Rust analyzer without Lean.

## Supported proofs

Efct derives obligations from its existing Python HIR. The arithmetic
fragment consists of integer literals, unary plus and minus, addition,
subtraction, multiplication, and comparisons. The only variables are
parameters declared as exact `int` that the function never rebinds. Runtime
boundaries use CPython exact-type checks, which exclude booleans and integer
subclasses. Lean's `omega` tactic can solve linear arithmetic obligations and
may leave nonlinear goals unresolved.

Efct can eliminate a branch's effects when it proves an `if` comparison
always true or false. It checks both branches and retains the effects of
evaluating the condition. Within a branch it can use the truth value of a
supported enclosing comparison to prove that a nested branch is unreachable,
a divisor is nonzero, or an index of a homogeneous fixed tuple is within
Python's positive or negative bounds. If only one branch falls through, its
comparison also applies to later statements in the same block. Unsupported
expressions and inconclusive proofs retain the ordinary static result.

```python
from efct import pure

@pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        print("unreachable")
    return x * 2

@pure()
def safe_divide(x: int, divisor: int) -> int:
    if divisor == 0:
        return 0
    return x // divisor

@pure()
def lookup(x: int, i: int) -> int:
    if i >= -2:
        if i < 2:
            return (x, 5)[i]
    return 0
```

## Build and test

Install Lean 4.31.0 from its official release and verify the archive before
extracting it. The Linux x86-64 CI job verifies a pinned archive SHA-256 and
tests both the Rust analyzer and the installed Python package. Use an absolute
path to the actual Lean executable in an installation controlled by the build
and deployment operator.

```sh
export EFCT_EXPERIMENTAL_LEAN_BIN=/absolute/path/to/lean-4.31.0-linux/bin/lean
"$EFCT_EXPERIMENTAL_LEAN_BIN" --version
cargo test --locked -p efct-language-python

# From an active CPython 3.13 or 3.14 development environment
maturin develop
EFCT_TEST_LEAN=1 python -m pytest
```

For the static baseline, unset both variables and rebuild the extension before
running the same tests. `EFCT_TEST_LEAN` only sets the tests' expectations.

## Proof checking and trust

Each request carries one typed integer obligation and its lexical hypotheses.
The Lean kernel checks a theorem proving one of two universally quantified
alternatives. A fixed Lean audit checks the theorem's target and proof
constructor and permits only `propext` and `Quot.sound` in the transitive axiom
set. A separate process handles each request. Efct clears its environment,
limits its output and wall time, and passes Lean thread, memory and heartbeat
limits. It deduplicates obligations within one module analysis and caps the
number of requests and time spent on proofs. An unavailable executable, invalid
proof, subprocess failure or exhausted budget falls back to the Rust analyzer.

Efct trusts the configured Lean installation and its imports, the Rust
translation, the existing runtime contracts, and the host. The subprocess uses
the host's ordinary process permissions. Keep the entire Lean installation
immutable and outside directories writable by Python projects under
verification. The experimental build has no production sandbox, runtime
toolchain-integrity manifest or portable proof receipts. Existing certificates
bind source and runtime dependencies, with Lean proof provenance outside their
public format. Broader Python semantics and ECMAScript have their own modeling
requirements.
