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

For supported pure functions, Efct sends the original CPython module AST and
the source span identifying the function. In small projects the request
includes the available project module ASTs. Lean resolves direct same-module
calls and absolute project imports from those ASTs, including both `from
module import function as alias` and `import module as alias`. Calls require
unambiguous bindings and explicit positional arguments. Lean can prove
direct recursion over integers when a natural-number measure strictly decreases on
every reachable self-call. It checks the rest of the function body using the
possible results of smaller calls.

The evaluator covers exact integers, Booleans, `None`, strings, bytes,
optional values written as `T | None` over supported types, and fixed tuples.
The evaluator can construct frozen slotted records and read their fields.
It also checks closed `Result` matches over `efct.Ok` and `efct.Err`.
For `FrozenMap` with scalar keys and values, it models duplicate keys during
construction and missing keys during lookup. It checks membership-based
equality of frozen sets with scalar elements.
It tracks aliases of local lists across append statements and supports `len`
and `sum` on those lists. It supports short-circuit expressions and chained comparisons
of integers, strings, and bytes. String operations use Unicode code points,
and byte operations use byte values. Concatenation and the builtin `len`
are modeled for both. The evaluator also models length and signed indexing
for variadic tuples of supported scalar values, including empty tuples.
It tracks local assignments through branches and checks assertions. It
supports `for` over fixed tuples and checks `break`, `continue`, and the
loop `else` path. For `range` and variadic tuples, Lean proves safe execution
over arbitrary finite lengths, including zero. Those loops can update integer
locals that were already bound at entry. For integer `while` loops with a
supported comparison against a constant, Lean can check that each iteration
decreases a natural-number measure. The bounded proof also handles loops that
exit in at most three iterations for every input.

Lean models `ZeroDivisionError` from integer division and modulo,
`IndexError` from tuple indexing, and supported built-in and custom
exceptions. Ordinary `try` blocks can use ordered handlers, bound exception
names, re-raising, `else`, and `finally`. The evaluator carries the locals at the
raising expression into the handler. A finalizer runs before a pending return,
exception, `break`, or `continue` takes effect. A return expression is evaluated
before the finalizer. Assertions are checked both with and without CPython
optimization. The evaluator partitions modeled exception group leaves for
`except*` and `contextlib.suppress`. The model tracks exception classes and
explicit string messages. For modeled single exceptions it can also check
`str(error)` in a handler.

Lean checks that evaluation returns normally for every allowed input
without reaching a modeled console operation. For declarations that permit
registered built-in exceptions or exception group leaves, Lean can also
prove that any escaping exception is covered by that declaration. The evaluator can
invoke certified integer callbacks and specialize a higher-order call to a
known project function. For exact strings, it models `strip` and `lower`
as total deterministic transformations whose contents are unconstrained. The evaluator defines signed
integer division, modulo, positive and negative tuple indices, and evaluation
of call arguments before the callee body. The whole-function proof uses
nonnegativity of integer squares, including squares computed from local values.
It treats a reached `print`
statement as outside pure evaluation, so a proof can establish that such a
statement is unreachable. The Rust analyzer still validates call targets and
the runtime checks their identities.

```python
from efct import partial, pure

@pure()
def lookup(values: tuple[int, int], i: int) -> int:
    return values[i if i >= -len(values) and i < len(values) else 0]

@pure(partial.Raise(ZeroDivisionError))
def divide(x: int, divisor: int) -> int:
    return x // divisor

@pure()
def safe_divide(x: int, divisor: int) -> int:
    return divide(x, divisor if divisor != 0 else 1)
```

The request is bound to the source ASTs, module name, function span, and
pinned Lean revision. Efct checks external symbol definitions for
overrides of `len`, `range`, and built-in exceptions before using the
corresponding models. The CPython frontend,
the correspondence between the Lean evaluator and CPython, and runtime
exact-type and dependency contracts are part of the trust boundary. Existing
HIR obligations and ordinary analysis handle constructs outside the AST
fragment, including mutual recursion, higher-order calls, list mutations in
variable-length loops, and external APIs. A project AST snapshot over
the request budget can still use module-local proofs.

## Build and test

Install Lean 4.31.0 from its official release and verify the archive before
extracting it. The Linux x86-64 CI job verifies a pinned archive SHA-256 and
tests both the Rust analyzer and the installed Python package. Use an absolute
path to the actual Lean executable in an installation controlled by the build
and deployment operator. On Unix, the Lean-enabled build precompiles the
bundled AST checker. Each proof process imports that build's checker from a
private temporary directory and checks its own source-bound theorem.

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
