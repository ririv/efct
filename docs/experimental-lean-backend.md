# Experimental Lean backend for Python

Efct can use Lean 4 to refine its Rust static analysis of exact integer
operations in Python. This is an experimental build option on Unix. The
standard Python and npm packages use the Rust analyzer without Lean.

## Supported proofs

Efct derives obligations from the existing Python HIR. It models integer
literals, unary plus and minus, addition, subtraction, multiplication, and
comparisons over parameters declared as exact `int` that the function never
rebinds. Runtime boundaries enforce CPython exact types. Conditions can
combine these comparisons with `and`, `or`, `not`, and Python chained
comparisons. Lean's `omega` tactic handles linear arithmetic. The checker
also uses a kernel-checked nonnegativity lemma to reason about products
of an integer expression with itself.

A proved `if` condition can remove the effects of the unreachable branch.
Efct still checks both branches and retains the effects of the condition.
Within a branch, a conditional expression, or a later short-circuit operand,
Efct can use the appropriate condition facts to prove a divisor nonzero or
an index of a homogeneous fixed tuple in bounds. An `if` condition also
applies to later statements in the same block when only one branch can
fall through. Index bounds include Python's negative indices.

```python
from efct import pure

@pure()
def calculate(x: int, y: int) -> int:
    if x < y and y <= x:
        print("unreachable")
    return x * 2

@pure()
def safe_divide(x: int, divisor: int) -> int:
    return x // divisor if divisor != 0 else 0

@pure()
def lookup(x: int, i: int) -> int:
    if -2 <= i < 2:
        return (x, 5)[i]
    return 0

@pure()
def positive_scale(value: int, offset: int) -> int:
    return value // (offset * offset + 1)
```

## Proofs from the CPython AST

For supported pure functions, Efct sends the complete original module AST
with the source span identifying the function. Lean checks the selected
function's AST and constructs its own typed fragment. The first fragment
covers functions with exact integer parameters, integer or Boolean returns,
integer arithmetic and comparisons, short-circuit Boolean expressions,
conditional expressions, and `if` blocks with returns.

Lean checks that evaluating the modeled function body returns a value for
every assignment of exact integer inputs. Its evaluator defines which sides
of a branch execute, how floor division and modulo round for signed integers,
and when a zero divisor makes evaluation fail. Rust uses a checked theorem
from this path to discharge integer division and modulo exceptions. If the
AST proof cannot finish, the existing HIR obligations and ordinary verifier
are available as fallbacks.

```python
@pure()
def exceeds(x: int, y: int) -> bool:
    return y > 2 and x // (y - 2) > 100

@pure()
def quotient(x: int, y: int) -> int:
    return x // (y if y != 0 else 1)
```

The request is bound to the source AST, function span, and pinned Lean
revision. The CPython frontend, the correspondence between the Lean
evaluator and CPython, and runtime exact-type contracts are part of the
trust boundary. The AST path verifies the selected function's modeled body.
The Rust analyzer continues checking declarations, dependencies, and effects
outside this fragment.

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

The versioned JSON request for HIR obligations carries the source SHA-256, the function and
expression spans, parameter slots, scoped hypotheses, and the typed goal.
Lean decodes the request and builds the two universally quantified
propositions for proving or refuting the goal. Its kernel checks the proof.
The fixed audit checks the theorem against the decoded request and permits
only `propext` and `Quot.sound` in its transitive axiom set. A separate
inconclusive result authorizes no refinement.

Rust matches each structured reply to the exact request SHA-256 and the
pinned Lean revision. Efct bounds each subprocess's output, wall time,
thread count, memory and heartbeats, clears its environment, and reuses
results for identical requests during module analysis. Unsupported
expressions, inconclusive proofs and subprocess failures use the
conservative static result.

The configured Lean installation and imports, source-to-obligation
translation, existing runtime contracts, and host are trusted. Keep the Lean
installation immutable and operator-controlled. Production process
isolation, runtime integrity verification of the entire Lean installation,
and portable proof provenance in public certificates are M3 work.
