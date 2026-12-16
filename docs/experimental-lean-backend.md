# Experimental Lean backend for Python

Efct can use Lean 4 to prove function and module initialization contracts
from the CPython AST. Lean checks the whole body, including which operations
execute and which exceptions escape. Building Python with
`EFCT_EXPERIMENTAL_LEAN_BIN` requires a checked Lean proof for every function
body and declared module initializer. The same requirement applies to
`efct check`, `efct run`, and runtime certification. Unavailable or unproved bodies
produce `P1601`. The Python build without that variable uses the Rust backend.
Rust still performs type and dependency validation and supplies candidate
effect bounds for inferred contracts.

## Proofs from the CPython AST

For supported `pure` and `effects` declarations, Efct sends the original
CPython module AST and the source span identifying the function or module
initializer. In small projects the request
includes the available project module ASTs. Lean resolves direct same-module
calls and absolute project imports from those ASTs, including both `from
module import function as alias` and `import module as alias`. Calls require
unambiguous bindings and explicit positional arguments. The snapshot also
includes modules that define only constants or exception classes. Lean can prove
termination of direct and mutual recursion with integer arguments and
integer, Boolean, or `None` results when a natural-number measure strictly
decreases on every reachable recursive call.
For a mutually recursive group the measure can use both the arguments and
the current function. It checks each body using the possible results of
smaller calls. A contract that permits divergence can also be proved by checking
every finite recursion prefix. Lean checks the effects of every reached step,
including exceptions that propagate through recursive calls. This proof can
succeed when recursion terminates for some inputs and runs indefinitely for others.
The recursion model assumes an unbounded call stack. CPython can raise
`RecursionError` at its interpreter limit.

For supported module initializers, Lean checks top-level calls in source
order, including references to earlier immutable literal constants. It
checks project imports whether Python starts the imported initializer or
reuses its cached module. An uncached import also checks the effects of
the imported initializer.

The evaluator covers exact integers, Booleans, `None`, strings, bytes,
optional values written as `T | None` or `typing.Optional[T]` over supported
types, and fixed tuples. A homogeneous fixed tuple can satisfy a variadic
tuple annotation.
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
over arbitrary finite lengths, including zero. Variable-length `for` loops
and ranked `while` loops carry integers, Booleans, strings, bytes, and appends
to existing integer lists. A `for` target already bound to a supported type
keeps its previous value if the iterator is empty and otherwise keeps the
value from the final iteration. Aliases of one list share one carried value.
List aliases used this way must keep their bindings throughout the loop body. Lean follows early returns
and verifies the code reached after `break`, which skips the loop's `else`.
An enclosing exception handler sees updates made before the failure in the
current iteration. An enclosing finalizer runs on return or when an exception
escapes. For integer `while` guards with a supported comparison against a
constant, including a comparison in an `and` expression, Lean can check that
each iteration decreases a natural-number measure. The bounded proof also handles
loops that exit in at most three iterations for every input. A loop containing
only `pass` or `continue` diverges whenever its literal or local Boolean
condition is true. Lean checks that outcome against the declaration.

Lean models `ZeroDivisionError` from integer division and modulo,
`IndexError` from tuple indexing, and supported built-in and custom
exceptions. Ordinary `try` blocks can use ordered handlers, bound exception
names, re-raising, `else`, and `finally`. The evaluator carries the locals at the
raising expression into the handler. A finalizer runs before a pending return,
exception, `break`, or `continue` takes effect. A return expression is evaluated
before the finalizer. Assertions are checked both with and without CPython
optimization. The evaluator partitions modeled exception group leaves for
`except*` and `contextlib.suppress`. A `suppress` manager starts protecting
code after its arguments evaluate and binds `None` when it has an `as` target.
The model tracks constructed exception instances, their classes, and explicit
string messages. It evaluates an explicit raise cause after evaluating the
primary exception. A bare `raise` outside a locally known handler can reach
an exception active in the caller. The evaluator models `str(error)` on known
single exceptions and allows arbitrary text for the rendering of a modeled
exception group.

Lean checks that all evaluation outcomes conform to the declaration for
every allowed input. This can include permitted built-in and project-defined
exceptions, exception group leaves, divergence, and external effects. Lean uses the
registered standard-library signatures and effects for calls such as
`time.time_ns`, `random.randint`, `os.getenv`, `os.remove`, and `io.open`.
Literal file modes determine whether `open` needs read access, write access,
or both. The proof checks the arguments before checking the operation's
effect and considers all outcomes the registry permits for each invocation.
Results, exceptions, and their messages may vary from call to call. File
handles and other opaque API results can be stored or discarded.
Lean also checks calls against configured external signatures and effect
declarations that the trust policy permits. Supported external returns
include tuples, optional values, results, and collections with scalar
elements. An external declaration can permit a built-in exception family
or specify the built-in families of an exception group's leaves. Lean
checks escaping groups against their leaf declarations and accounts for
the subclasses an external boundary may raise.
The evaluator can invoke certified callbacks on immutable data, including
tuples and `Result` values, and specialize a higher-order call to a known
project function. A generic `EffectCallable` can return, raise, or diverge.
Lean tracks its effect variable through invocation and checks the concrete
effects when the caller supplies a known callback. The model gives repeated
calls to the same pure callback with equal arguments equal results.
For exact strings, it models `strip` and `lower`
as total deterministic transformations whose contents are unconstrained. The evaluator defines signed
integer division, modulo, positive and negative tuple indices, and evaluation
of call arguments before the callee body. The whole-function proof uses
nonnegativity of integer squares, including squares computed from local values.
The Rust analyzer still validates call targets and the runtime checks their
identities.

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
exact-type and dependency contracts are part of the trust boundary. Some
recursive and higher-order calls, list rebinding in variable-length loops,
and splitting external exception groups with dynamically dispatched methods
are outside the Lean model. A proof can still succeed when it establishes
that an unmodeled `if` arm is unreachable. Efct declines project proofs when
a project module shadows a modeled system module. A project AST snapshot
over the request budget can still use module-local proofs when those proofs
have all the source they need.

## Build and test

Install Lean 4.31.0 from its official release and verify the archive before
extracting it. The Linux x86-64 CI job verifies a pinned archive SHA-256 and
tests both the Rust analyzer and the installed Python package. Use an absolute
path to the actual Lean executable in an installation controlled by the build
and deployment operator. On Unix, the Lean-enabled build precompiles the
bundled AST checker. Proof processes for one analysis import that build's
checker from a shared private temporary directory. Each process checks its
own source-bound theorem.

```sh
export EFCT_EXPERIMENTAL_LEAN_BIN=/absolute/path/to/lean-4.31.0-linux/bin/lean
"$EFCT_EXPERIMENTAL_LEAN_BIN" --version
cargo test --locked -p efct-language-python

# From an active CPython 3.13 or 3.14 development environment
maturin develop
EFCT_TEST_LEAN=1 python -m pytest
```

For the Rust suite, unset both variables, rebuild the extension and run
`python -m pytest`. `EFCT_TEST_LEAN` only sets the tests' expectations.

## Proof checking and trust

The versioned JSON request carries the CPython AST, the function or module
initializer span, the allowed effects, and the trusted external contracts.
Lean builds and checks a universally quantified theorem over the evaluation
outcomes. The audit decodes the same request to check the target and permits
only `propext` and `Quot.sound` in the proof's transitive axiom set.

Rust matches each structured reply to the exact request SHA-256 and the
pinned Lean revision. Efct bounds each subprocess's output, wall time,
thread count, memory and heartbeats, and clears its environment. A missing
AST or failed proof rejects the analysis and prevents runtime certification.

The configured Lean installation and imports, source-to-obligation
translation, existing runtime contracts, and host are trusted. Keep the Lean
installation immutable and operator-controlled. Production process
isolation, runtime integrity verification of the entire Lean installation,
and portable proof provenance in public certificates are M3 work.
