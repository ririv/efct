# Lean backend development handoff

> Historical handoff for the original prototype. The current Python Lean
> checker takes the CPython AST and checks entire bodies. See [Experimental
> Lean backend for Python](experimental-lean-backend.md) for the current
> implementation and test instructions.

> Status: experimental / uncompiled at handoff. This is a work order for the
> next developer or coding agent with a real Rust, CPython and Lean environment.
> It is not a certification of the current implementation.

## Read this first — agreed architecture and immediate assignment

This is the self-contained handoff for a new session. It supersedes earlier
architecture sketches that suggested inventing a new general-purpose IR.
The owner wants the next session to continue implementation, not simply
produce another proposal. Preserve existing working code and validation
guarantees; run and repair the prototype before generalizing it.

**Agreed direction:** reuse Efct's existing CPython AST frontend, protocol
AST, Python HIR, effect model, Rust analysis and runtime contracts. Introduce
Lean 4 directly as an additional proof/verification backend. Start with
targeted obligations; progressively give Lean a typed view of existing HIR
and formalize the supported execution semantics. Do not replace the existing
IR or create a parallel Python parser. Do not depend on Anneal to analyze
Python. The detailed architecture, milestone gates and execution brief are
in sections 9–14 below.

## 1. Objective and design decisions

Efct currently enforces effect and partial-behavior contracts using a deliberately
closed static subset. The objective is to accept more **provably valid** programs
without weakening that contract or fail-closed behavior.

Keep the existing Rust analyzer as the fast path. Add Lean 4 as a supplementary
proof backend for obligations that are semantically modeled but unresolved by
the static analysis. Prefer a separate, controlled Lean process over embedding
Lean via FFI for now. Anneal (https://github.com/google/anneal) is a design
reference for proof replay, toolchain packaging, auditable receipts and TCB
management, not a required dependency or a Python/ECMAScript semantic model.

Do not start by formalizing the entire language, rewriting the analyzer, adding
Lean annotations to user programs, or expanding the certified syntax wholesale.
The existing decorators and effect declarations remain the primary user-facing
specification. A failed proof search is not proof of a violation; it must leave
the previous conservative result in place.

## 2. Repository state

- Repository: https://github.com/ririv/efct
- Draft PR: https://github.com/ririv/efct/pull/1
- Branch: `experimental/lean-effect-backend`
- Base commit: `ee70c414ea24093d6c124a28caf92b36e74afe32`
- Prototype head before this handoff: `3e4475d0cd822a36de0bae50d690cf8c66fdb8ce`
- No changes were merged into main. Continue on the experimental branch, or
  branch from its latest head if necessary. Check for newer commits first.

The prototype was authored through GitHub's file APIs. No compilation, real
Lean execution, integration tests, benchmarks or end-to-end certificate checks
were performed. A GitHub commit and a draft PR do not imply that the code works.

### Code map

| File | Role |
| --- | --- |
| [lean_guard.rs](../crates/language-python/src/analyzer/lean_guard.rs) | New exact-integer guard renderer, Lean subprocess client, axiom-report parser and unit tests |
| [statements.rs](../crates/language-python/src/analyzer/statements.rs) | Python `if_statement`: consult Lean only when `static_boolean` is unknown |
| [analyzer/mod.rs](../crates/language-python/src/analyzer/mod.rs) | Module registration; repeated body analysis and effect fixed point |
| [expressions.rs](../crates/language-python/src/analyzer/expressions.rs) | Future nonzero/index proof obligations; currently unchanged |
| [engine/lib.rs](../crates/engine/src/lib.rs) | Shared effect propagation, call edges, divergence; unchanged |
| [termination/evidence.rs](../crates/language-python/src/analyzer/termination/evidence.rs) | Existing restricted termination proof patterns; future extension point |
| [certificates.py](../python/efct/certificates.py) | Existing runtime certificate view; no Lean evidence integrated yet |
| [test_lean_guard.py](../tests/integration/analyzer/test_lean_guard.py) | Positive and negative Python analyzer integration cases |
| [experimental-lean-backend.md](experimental-lean-backend.md) | Prototype usage and known trust limitations |

Read current repository instructions and CI configuration before changing files.
No new dependency or CLI argument has been added to the prototype.

## 3. What the prototype does

1. The existing static analysis computes the truth of an `if` guard.
2. For unknown guards only, `prove_guard` tries to render a single comparison
   of exact integer expressions into a Lean proposition.
3. Variables become universally quantified, freshly numbered Lean `Int`
   binders; source identifier text and arbitrary Lean code are never injected.
4. Only integer literals, integer local names, unary +/- and binary +, -, *
   are supported. No assumptions about values, division, calls, heap reads,
   or user-supplied axioms are accepted.
5. Rust runs the configured Lean binary via `--stdin`. The generated theorem
   uses `omega`; the process result and the fixed theorem's axiom report are
   checked. The current tactic primarily handles linear arithmetic.
6. If the negation is proved, classify the guard as false; if the proposition
   is proved, classify it as true; otherwise keep Unknown.
7. Reuse the existing static branch merge, flow, effect-origin and call-edge
   logic. The condition itself and both branches still undergo normal analysis.

The opt-in is **build-time** `EFCT_EXPERIMENTAL_LEAN_BIN` via Rust
`option_env!`. Normal builds do not need Lean. The environment variable
`EFCT_TEST_LEAN=1` only selects tests, and cannot enable an already-built
extension. There is no `--backend=lean`, `efct setup lean`, Mathlib project,
persistent worker, proof cache, receipt or JS/TS support yet.

## 4. P0: reproduce and establish a green baseline

Use a trusted development machine, not an untrusted project directory.
Install the Rust toolchain specified by the repository (Cargo workspace uses
edition 2024), CPython 3.13 or 3.14 as supported by the project, the repository's
Python dev dependencies (including pytest, maturin), and a trusted Lean 4
toolchain. Record exact OS, architecture and versions. Follow any repository
lockfiles and CI commands rather than upgrading dependencies indiscriminately.

```sh
git clone https://github.com/ririv/efct.git
cd efct
git switch experimental/lean-effect-backend
git status --short
git log -1 --oneline
rustc --version
cargo --version
python --version

# Baseline: no Lean available to the compiled verifier.
unset EFCT_EXPERIMENTAL_LEAN_BIN EFCT_TEST_LEAN
cargo fmt --all -- --check
cargo test -p efct-language-python
cargo test --workspace

# Build the Python native extension in an active supported virtual environment.
maturin develop
python -m pytest
```

If the repository's CI uses different workspace features or setup commands,
use those too. Fix formatting/build errors introduced by the prototype, and
distinguish existing main-branch failures from regressions. Preserve the
static-only baseline including diagnostics and golden fixtures.

### Test Lean independently

Use the actual absolute Lean binary in the chosen installed toolchain, not
an elan shim, PATH lookup, or a binary provided by code being verified.
Record the version and installation identity; production pinning is still
a separate task.

```sh
export EFCT_EXPERIMENTAL_LEAN_BIN=/absolute/path/to/toolchain/bin/lean
"$EFCT_EXPERIMENTAL_LEAN_BIN" --version

cat <<'LEAN' | "$EFCT_EXPERIMENTAL_LEAN_BIN" --stdin
import Lean
set_option warningAsError true
set_option maxHeartbeats 100000
theorem efct_guard (v0 : Int) : ¬ (v0 + (1 : Int) ≤ v0) := by
  omega
#print axioms efct_guard
LEAN

cargo test -p efct-language-python lean_guard -- --nocapture
maturin develop
EFCT_TEST_LEAN=1 python -m pytest tests/integration/analyzer/test_lean_guard.py -v
```

Check the actual stdout/stderr and return status. Verify that the pinned Lean
release supports the invocation, imports, options, tactic and axiom-report
format; do not make the parser permissive merely to turn tests green. Also
test a false theorem and a theorem using `sorry`, independently of Efct.
Run positive tests with no skips. Cargo normally tracks `option_env!`
changes; if in doubt use separate build directories or clean the target
crate and rebuild the extension. Confirm the imported native module is the
one just built.

### End-to-end example

```python
from efct import pure

@pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        print("unreachable")
    return x * 2
```

Expected outcomes, not observed results:

| Case | Static-only | Lean-enabled |
| --- | --- | --- |
| Example above | Reject | Accept |
| `if x > 0: print(...)` | Reject | Reject |
| `if x + 1 > x: pass; else: print(...)` (properly indented) | Reject | Accept |
| Guard `x // 0 > x` | Reject | Reject |
| Unknown call in unreachable branch | Reject | Reject |
| Ordinary existing accepted function | Accept | Accept |
| Lean missing, invalid, failing or timing out | N/A | Conservative static result |

Add tests using the public CLI, real decorated function import/call,
`efct run` and a caller in another verified module, not just `check_ast`.
Inspect runtime plan and dependency binding: static acceptance must not
leave the runtime path inconsistent when unreachable calls are removed.
Confirm legitimate builtins still bind correctly, and monkey-patched or
otherwise mismatched runtime identities are not silently accepted.

## 5. P0: soundness and operational review

Treat the following as explicit blockers before enabling Lean by default or
shipping a Lean-enabled wheel/package. These are review targets, not claims
that a specific exploitable bug has already been reproduced.

- **Semantic correspondence:** show that every rendered expression denotes
  the same value as the corresponding supported Python operation under Efct's
  runtime type contracts. Review exact-int enforcement, subclasses and bool,
  integer literals, unary operators, local rebinding, definite assignment,
  branch joins, exception paths, callbacks and runtime interference. Verify
  that repeated references really denote the same value while evaluating the
  guard. State how resource failures, signals and asynchronous interference
  fit the existing guarantee. Never interpret ECMAScript Number as Lean Int.
- **Correct scope:** prove universally over all legal inputs, not a sample or
  an AI-supplied assumption. Only the proven-unreachable branch may lose its
  effects/call edges; guard evaluation and all reachable effects remain.
  Keep diagnostics for unsupported syntax and invalid calls. Audit analysis
  refinement, recursive divergence, exception handling, and runtime plans.
- **Trusted toolchain:** absolute build-time path is not integrity checking.
  Pin Lean and all transitive imports/libraries and validate their hashes.
  Review platform-specific executable/DLL/library search paths, symlinks,
  races between checking and executing, and any other mutable dependencies.
  Do not trust a project-provided compiler, cache, proof verdict or exit code.
- **Proof auditing:** the current textual `#print axioms` parser is a
  provisional interface. Verify the exact theorem target and transitive
  axiom closure using a structured trusted audit or proof replay. Reject
  `sorryAx`, arbitrary axioms, missing or wrong obligations, unknown
  reports and any unapproved proof mechanism. Review the explicit standard
  axiom allowlist; a proof of an unrelated proposition cannot discharge a goal.
- **Subprocess resilience:** timeout currently starts after stdin write and
  stdout is read after waiting for exit. Review potential pipe blocking,
  descendant processes holding pipes, bounded stdout/stderr, invalid UTF-8,
  child reaping, CPU/memory limits, filesystem isolation and network access.
  A per-invocation time limit is not a sandbox or a global resource budget.
  Do not run arbitrary Lean source or untrusted project modules.
- **Certificates:** bind accepted evidence to the source snapshot, function,
  exact obligation, semantic model version, proof/checker and Lean toolchain
  identity, dependency closure and audit assumptions. Cover import/startup,
  static CLI and verified execution, not just one analysis entry point.
  A cache hit without verified binding must never authorize acceptance.

Add adversarial tests for unsupported expressions, distinct names versus
repeated names, non-integer locals, condition side effects, reachable effects,
tainted reports, missing executable, nonzero exit, timeout, output limits,
and tampered/mismatched evidence. Test valid and invalid cases with real
Lean; mocks only supplement, not replace, those tests.

## 6. P1: turn the experiment into a reusable proof backend

After the P0 acceptance matrix is green, separate transport, proof model
and Python-specific translation. A possible design (names not mandatory):

- Typed `ProofObligation`: source span, canonical typed expression,
  universally quantified bindings, allowed assumptions, goal and semantic
  version. No arbitrary Lean snippets in the protocol.
- `ProofOutcome`: Proved with checked evidence, Unknown with a reason,
  and operational error; a counterexample is a separate concept and
  must not be inferred from failed proof search.
- `ProofBackend`: a static path and Lean implementation with deterministic
  policy, explicit backend identity and resource limits.
- Dedicated trusted Lean definitions/theorems for the expression fragment;
  machine-readable audit and replay. Prefer a versioned checked protocol.
- Per-analysis deduplication first, then persistent proof cache only after
  evidence and toolchain integrity binding. The analyzer revisits function
  bodies during effect refinement, so repeated process starts may be costly.
- Explicit backend selection and user diagnostics once the lifecycle and
  trust model are settled. Preserve default static-only installation and
  existing behavior unless the new policy is intentionally enabled.

Add a reproducible opt-in CI job with pinned Lean and both static-only and
Lean-enabled test matrices. Report proof success, unknown, error, number
of subprocess invocations, and elapsed time for representative programs.
Evaluate a persistent worker only after correctness and measured need.

## 7. P2+: expand verified code, not the trust assumptions

Implement incrementally, one semantic fragment at a time:

| Order | Extension | Acceptance example / condition |
| --- | --- | --- |
| 1 | Path-sensitive guards and nonzero obligations | Prove division safe under a dominating nonzero check; preserve modeled exceptions on reachable zero paths |
| 2 | Bounds and nonlinear arithmetic | Prove tuple index in range or nonzero square-plus-one; choose appropriate trusted tactics/libraries rather than assuming omega solves nonlinear goals |
| 3 | Loop invariants and termination | Prove a well-founded decreasing measure under modeled loop semantics; no false totality for recursive exceptions or divergence |
| 4 | Shared backend / ECMAScript frontend | Distinguish BigInt from IEEE-754 Number including NaN, infinities, rounding and signed zero |
| 5 | Heap, ownership, aliasing, escape | Permit fresh local mutation only with evidence that externally observable state and input contracts are respected |
| 6 | Broader semantic formalization | Prove analyzer rules sound against a defined operational/effect-trace semantics; shrink trusted components where possible |

Use Lean's proof infrastructure and evaluate reuse of Mathlib and verification
condition generation when justified. Pin dependencies and audit axioms.
Do not introduce new external trust declarations merely to make an example
pass. Unknown semantics remain unsupported; they are not a proof obligation
that can be solved by an unrelated arithmetic theorem.

For the long-term model, a successful proof must bound external effects for
all legal executions, including prefixes of nonterminating computations and
exceptional exits. External read effects must be represented even if the
result is discarded; no writes alone is not purity. Normal termination and
modeled exceptions are separate partial-behavior obligations. Keep Python
and ECMAScript semantic differences explicit.

## 8. Definition of done for the next handoff

The next developer/agent should deliver actual test evidence, not just code:

- [ ] Confirm the branch builds and format/lint checks pass.
- [ ] Capture exact trusted Lean version and actual axiom-report output.
- [ ] Run the real Lean unit tests and all positive/negative integration tests.
- [ ] Demonstrate the same source rejected static-only and accepted with Lean.
- [ ] Demonstrate reachable effects, missing/failing Lean and unsafe or
      unsupported conditions remain rejected when the contract requires it.
- [ ] Exercise import/runtime/CLI and cross-module behavior.
- [ ] Run the existing regression suite in both configurations; explain any
      intended changes, skips, or pre-existing failures.
- [ ] Record soundness findings, remaining trust assumptions and a prioritized
      fix list; keep the PR draft until these are reviewed.
- [ ] Update PR #1 with commands, actual outcomes, commit IDs, environment
      versions and evidence of the difference in accepted programs.

Do not merge or release merely because the arithmetic examples pass. This
prototype is intentionally narrow. The project's success criterion is a
larger set of verified programs with the same effect contracts and a
transparent, auditable trust boundary.

## 9. Starting instruction for the next coding agent

> Continue the existing Lean backend draft PR in ririv/efct. Read this
> handoff and repository instructions, establish static-only and real
> Lean-enabled test baselines, fix the prototype's correctness and build
> problems, then add the necessary adversarial and runtime integration tests.
> Do not weaken fail-closed behavior, trust arbitrary Lean code, or expand
> the language subset until the proof-to-effect connection is sound. Report
> actual commands and results in the PR, and leave it in draft pending
> soundness review.


## 10. Existing program representations — reuse them

The original conversation clarified that HIR is not a proposed new component.
It is already in the repository. IR is a general term for intermediate
representation; HIR is the high-level IR. Do not assume Efct already has
a single executable language-neutral IR covering all languages.

At the prototype's base revision, the Python pipeline is:

```text
Python source bytes
    |
    | encoding detection + SHA-256
    v
CPython native parser (Py_CompileStringObject, PyCF_ONLY_AST)
    |
    v
Efct Protocol AST (ProtocolEnvelope / SourceLanguage::Python / ModuleNode)
    |
    | lowering
    v
Existing Python HIR (Module, Function, Statement, Expression)
    |
    v
Rust analyzer (type resolution, locals, calls, control flow, effects)
    |
    v
Shared effect engine (EffectFormula / FunctionEffects / fixed point)
    |
    v
Diagnostics + runtime plans + certificate / runtime binding
```

The Python wrapper calls the native frontend; it does not parse source using
Python's ast.parse. The CPython frontend calls the C API using PyO3 and obtains
an AST without executing the target program. Preserve this property.

### Where to look

| Existing source | What to reuse |
| --- | --- |
| [python/efct/frontend.py](../python/efct/frontend.py) | Source decoding, source digest, native prepared-module/check entrypoints |
| [crates/frontend-cpython/src/lib.rs](../crates/frontend-cpython/src/lib.rs) | Native CPython parsing and conversion to protocol nodes |
| [crates/protocol/src/lib.rs](../crates/protocol/src/lib.rs) | Serializable source envelopes, language/runtime identities, Python and ECMAScript nodes |
| [crates/language-python/src/lowering/mod.rs](../crates/language-python/src/lowering/mod.rs) | Supported-syntax lowering; contract and module interpretation |
| [crates/language-python/src/hir/mod.rs](../crates/language-python/src/hir/mod.rs) | Existing Python HIR, including FunctionDeclaration and control-flow statements |
| [crates/language-python/src/lib.rs](../crates/language-python/src/lib.rs) | PreparedModule, check/runtime entrypoints |
| [crates/language-python/src/analyzer/mod.rs](../crates/language-python/src/analyzer/mod.rs) | AnalysisEnvironment, FunctionAnalyzer, signatures, refinement |
| [crates/language-python/src/analyzer/statements.rs](../crates/language-python/src/analyzer/statements.rs) | Statement semantics, flow sets, effects, branch and loop handling |
| [crates/language-python/src/analyzer/expressions.rs](../crates/language-python/src/analyzer/expressions.rs) | Expression types and partial behaviors |
| [crates/language-python/src/analyzer/calls.rs](../crates/language-python/src/analyzer/calls.rs) | Call analysis, effect propagation and registered behavior |
| [crates/language-python/src/runtime_plan.rs](../crates/language-python/src/runtime_plan.rs) | Runtime plan generation and certified boundary types |
| [crates/model/src/lib.rs](../crates/model/src/lib.rs) | Shared model; inspect its submodules for effect definitions |
| [crates/engine/src/lib.rs](../crates/engine/src/lib.rs) | Effect fixed-point computation, call edges, recursion and effect traces |
| [crates/language-typescript/src/lib.rs](../crates/language-typescript/src/lib.rs) | Existing ECMAScript verifier, separate language semantics |
| [crates/core/src/lib.rs](../crates/core/src/lib.rs) | Dispatch by language |
| [crates/startup-verification-cpython/src/lib.rs](../crates/startup-verification-cpython/src/lib.rs) | Startup and runtime verification entrypoints |
| [crates/runtime-contract-cpython/src/certificate_view.rs](../crates/runtime-contract-cpython/src/certificate_view.rs) | Certificate view / boundary evidence presentation |

Check the current source and repository history, since these paths describe
the prototype base, not necessarily future refactors.

For example, the CPython AST for a decorated add function contains
FunctionDef, decorator_list, arguments and BinOp. In Python HIR, the
decorator has already become FunctionDeclaration::BoundedPure with an
empty partial allowlist; the function body is Statement::Return containing
Expression::Binary. The HIR retains useful structure and source spans.

However, the existing HIR is not a complete formal execution semantics.
Expression names are not necessarily resolved stable symbol IDs, all
runtime type refinements are not stored in the HIR itself, and heap/alias
semantics are deliberately restricted. The shared engine's FunctionEffects
is an effect summary, not a complete program representation: once control
flow and expression relationships are reduced to a set of possible effects,
a prover cannot reconstruct them reliably.

### Rule for any new representation

Do not introduce a new generic IR just because Lean is added. Reuse the
existing HIR and enrich it only where a concrete proof requires missing
information. If necessary, derive a narrow typed semantic view from HIR
(e.g. typed expressions, resolved symbols and control-flow facts) and
version it. It is not a second source parser or an independently maintained
copy of the whole language. Preserve source mapping and bind the derived
representation to the original source snapshot.

If a wire representation is needed for Lean, use a stable schema derived
from the existing HIR or a deliberately restricted typed fragment. Lean
may mirror that fragment using inductive types and decode structured data.
That mirror is a formal model, not an excuse to fork or replace the Rust
HIR. Avoid an unchecked translation that silently drops unsupported nodes,
changes evaluation order or invents preconditions. Reject any unmodeled
construct at the relevant validation boundary. Maintain explicit tests of
the correspondence between Rust HIR, proof target and actual source.

For ECMAScript, preserve the existing protocol/frontend. Reuse proof
infrastructure and mathematically equivalent fragments, not Python's
semantics by assumption. A language-neutral IR is a possible future
refactoring only if real shared semantics justify it.

## 11. Target dual-backend architecture

```text
                  Existing Python / TS / JS source frontends
                                      |
                      Existing Protocol AST + Python HIR
                                      |
                         Typed semantic facts / contracts
                                      |
                   +------------------+------------------+
                   |                                     |
           Rust static fast path               Lean proof backend
           current effect analyzer           structured obligations
                   |                         later: HIR fragment semantics
                   |                                     |
                   |                             kernel-checked evidence
                   +------------------+------------------+
                                      |
                Same effect policy / runtime plan / certificate
                                      |
                        Verified or conservative rejection
```

The diagram is the target; the current implementation is only a local
hook in Python if_statement. It does not have a general HIR-to-Lean
backend or an independent end-to-end proof path yet.

There are two complementary integration depths:

1. **Near term — obligation discharge.** Rust knows the expression types,
   effects and execution site. Rust generates a structured mathematical
   obligation (e.g. branch unreachable, divisor nonzero, index in bounds)
   before relevant program information is lost. Lean discharges it.
   Rust applies only the specific proven refinement; existing analysis
   and effect propagation remain authoritative for everything else.
2. **Long term — proof-backed semantic verification.** Lean receives a
   checked/typed representation derived from the existing HIR, defines its
   operational semantics and produces a theorem that the function's behavior
   respects its contract. A verified condition generator may be shared by
   many proof obligations. Rust fast-path rules can eventually be justified
   against the same formal model. The scope grows incrementally; do not
   duplicate the whole analyzer just to make a second backend.

A function accepted by the Lean path must meet the same declaration,
type, runtime identity and trust policy as one accepted by the existing
path. The backend selector must not imply that two different meanings of
pure exist. A genuine contract violation cannot be overridden by asking
another prover. Conversely a conservative overapproximation is not proof
that a violating execution exists; a correctly bound proof may refine it.

### Responsibilities and expected engineering benefits

| Layer | Responsibility |
| --- | --- |
| Existing frontends and HIR | Parse source, preserve evaluation order and syntax, resolve/represent declarations, produce analyzable program data |
| Rust analysis | Fast checks, scope and type resolution, supported syntax and policy, effect inference, call/exception handling, orchestration |
| Formal semantics | Define how supported operations execute, what they observe/modify, exceptions and termination; justify any abstraction |
| Lean backend | Reuse proof tactics, mathematical libraries and checked reasoning rather than adding one Rust special case per expression pattern |
| Runtime and certificate | Ensure analyzed source, trusted dependencies, runtime identities and inputs match the assumptions under which evidence was obtained |

Lean is a theorem prover, not a ready-made Python effect analyzer.
The work saved is mainly the repeated implementation and maintenance
of mathematical inference and proof-checking logic. Python/ECMAScript
semantics, library contracts, lowering, proof obligation generation and
runtime binding still have to be engineered and audited. The initial
cost may be higher; lower marginal cost for new proofs is a hypothesis
to evaluate, not a measured result or a reason to skip semantic modeling.

### Process boundary and distribution

Start with the current Rust subprocess design; no FFI or Anneal runtime
dependency is necessary. Later use a versioned structured protocol and,
if justified by measurement, a persistent Lean worker with independent
proof checking, controlled environment and bounded resources. A pinned
Lean package or optional installation may eventually be distributed
alongside Efct. No untrusted PATH resolution, project-selected executable,
arbitrary Lean source or silent installation during verification.

Keep ordinary static-only wheels and npm packages lightweight. A future
backend option or setup command is a proposal, not an existing feature.
If a user explicitly requires Lean/proof-backed mode, missing toolchain or
unresolved evidence must be reported clearly; do not silently label a static
result a Lean proof. Hybrid mode may fall back only to valid static results.
Document the distinction between verification guarantees and proof provenance.

## 12. Formal target: verify effects, not merely arithmetic

The user's central question is whether Lean can verify external effects.
It can prove properties of a specified execution model; arithmetic
reachability is only the first demonstration. Define the behavior being
verified before broadening the prover.

A possible formal statement (mathematical sketch, not implemented Lean):

```text
For every permitted initial state and valid input,
for every execution prefix of the modeled function,
    observed_external_effects(prefix) ⊆ declared_external_effects.

For every modeled exceptional exit,
    exception_behavior is included in declared_partial_behaviors.

If Diverge is not permitted, prove termination under the stated model.
If no partial behavior is permitted, prove normal return satisfying
    the declared return and boundary contracts.
```

The external trace includes observation events (file reads, time, randomness,
environment, external state reads) as well as changes (console, writes,
network/process effects, etc.). A read does not become pure because its
return value is discarded. Include effects before exceptions and before
nontermination; a postcondition on normal returns alone is insufficient.
Preserve EFCT's distinction between external effects and partial behavior,
and the exact meaning of bare pure vs explicit empty pure() vs declared
partial/effect allowlists. If proving deterministic behavior, define the
equivalence of legal inputs and external observations; empty writes alone
does not establish determinism.

### First useful proof obligation: external effect reachability

```python
from efct import pure

@pure()
def calculate(x: int) -> int:
    if x + 1 <= x:
        print("unreachable")
    return x * 2
```

A theorem universally quantifying exact integer x and proving the guard
false is enough to eliminate that branch's modeled effects when the
translation and branch-refinement rule are justified. Do not confuse the
theorem with a proof of all Python execution semantics. Retain condition
evaluation effects and validate both branches as required by current
language rules. A reachable print still produces Console and its modeled
partial behaviors.

### Second useful proof family: partial behaviors and relational facts

Examples for later implementation, not supported claims about this PR:

```python
@pure()
def safe_divide(x: int, y: int) -> int:
    if y == 0:
        return 0
    return x // y

@pure()
def positive_divisor(x: int, y: int) -> int:
    return x // (y * y + 1)
```

The first needs a sound dominating path fact and its invalidation under
assignment/calls/joins. The second needs nonlinear arithmetic and accurate
Python integer semantics. Both share the same mathematical nonzero goal
rather than requiring a new hard-coded rule per expression. Preserve
Python floor division/modulo semantics, including negative operands, when
introducing those operations into the formal model. Arithmetic proof does
not override unrelated errors or an effectful operand.

### Third useful proof family: loops, objects and local mutation

Model loop invariants and well-founded measures. A proof of mathematical
termination is not automatically a proof of no modeled exception; consider
CPython recursion limits and the existing resource-failure policy.

For local mutation, use a heap/region model and explicit ownership,
freshness, alias and escape reasoning. The eventual goal is to verify
natural code such as local lists/dicts/arrays whose mutation is not
externally observable, while still rejecting unauthorized writes to
caller-owned or shared objects. Read effects, callbacks, descriptors,
overloaded operators, destructors, identity observations and object escape
must be modeled or excluded. Returning mutable values is a separate
boundary-contract design question, not automatically allowed by proving a
local mutation safe. Introduce new syntax support with evidence, rather than
attempting to bypass lowering's existing unsupported-node diagnostics.

### Proof integrity and the TCB

A proof of the wrong theorem is still the wrong result. Source-to-HIR
lowering, HIR-to-formal interpretation and primitive/API semantics must
either be verified or explicitly listed as trusted assumptions. A small
checker should validate an exact expected target, proof evidence, and
allowed axiom closure; untrusted proof search (including AI or SMT) may
produce candidate proofs but cannot decide acceptance. If AI is used, it
must not edit the expected proposition, weaken the decorator, widen trusted
effects, introduce sorry/axioms, or narrow allowed inputs to make proofs pass.
Protect policy, semantic definitions and verification infrastructure from
untrusted project code. Lean's kernel alone does not authenticate toolchain
binaries, input/source correspondence or the CPython runtime.

Anneal is a useful reference for compiler-IR capture, separate proof search
and checking, TCB audit, replay, isolation and receipts. Verify current
upstream source/docs before choosing any component. Its Rust-specific MIR
and formal semantics are not the solution to Python's language model.
Using Anneal to verify Efct's own Rust algorithms is a separate potential
project, not a prerequisite or part of this PR's completion gate.

## 13. Milestone gates for continuing implementation

Treat this as an executable development backlog. The owner expects work
to continue in a capable environment, not just documentation updates.

### M0 — recover and validate the submitted prototype

Complete sections 4–5 and 8. Check the actual branch diff, compile and format
it, install a trusted Lean toolchain, run both test modes, and repair failures.
Establish a baseline against the base commit when a regression is suspected.
Add explicit static-only rejection tests for the same positive Lean fixtures;
the existing test skips do not independently prove baseline rejection.
Add positive real-runtime import/call and project/CLI tests. Investigate
annotated-but-unassigned locals, path joins and exact type assumptions as
part of guard semantics review. If a soundness issue is found, disable the
affected proof refinement until corrected. Record failures as well as passes.

### M1 — build the shared proof boundary

Extract the Python-specific renderer from subprocess transport and replace
stringly typed proof requests with a minimal typed obligation/result schema.
Use existing HIR and analyzer facts, stable source spans and symbol bindings.
Introduce a small Lean project with fixed trusted imports, version pinning,
structured proof checking/audit, resource controls, per-analysis deduplication
and source/evidence identity. Preserve the default static backend and keep
the new one explicitly opt-in until security gates are complete.

Acceptance: positive and negative fixtures execute under a real pinned
Lean toolchain; wrong-target and untrusted evidence fail closed; verified
results are attributable to the exact obligation, code and backend.
Add opt-in CI and measure overhead. Avoid adding a generic IR or persistent
process just for architectural aesthetics.

### M2 — materially improve supported Python code

Implement path-sensitive external effect reachability and nonzero/index
obligations on existing supported integer/tuple semantics. Reuse a common
semantic expression fragment and theorem library. Add nonlinear proof
automation if justified and pinned. Include several genuinely useful
programs rejected by the old analyzer for proof precision (not because of
unsupported syntax). Show unchanged source passes the new verifier, and
paired reachable-effect / exception cases remain rejected. Record actual
coverage and timing; no invented percentages.

### M3 — close the production trust gap

Complete toolchain/runtime/evidence binding, proof audit/replay, subprocess
isolation and resource limits, runtime and project consistency, clear
diagnostics, CI and documentation. Integrate proof provenance into
Certificate/Receipt without pretending existing static certificates are
Lean proofs. Review all P0 blockers before publishing a Lean-enabled
release or enabling it by default. M0–M3 are the bounded near-term
implementation goal; finish as much as the available environment permits,
with a concrete blocker and reproducible evidence for anything incomplete.

### M4+ — broader semantic verification

Once the proof boundary is reliable, model a larger HIR fragment directly
in Lean. Extend loops and termination, then carefully expand containers,
local mutation and ownership/aliasing. Introduce new language operations
only with semantic correspondence and runtime contracts. Reuse infrastructure
for TypeScript/JavaScript with their own semantics. Proving the Rust fast
path sound relative to the model is a valuable longer-term goal. This is
not a demand to support every Python/JS feature in one PR; no general
decision procedure exists for arbitrary program effects or termination.

### Completion and reporting discipline

After each milestone, commit coherent changes and update the PR with:
- current commit and exact environment/toolchain versions;
- commands actually executed, status, passes/failures/skips;
- same-source baseline versus Lean-enabled outcomes;
- changed scope, trust assumptions, known false-positive risks;
- remaining blockers and the next concrete implementation step.

Keep PR #1 draft until soundness and release-policy review. Do not merge
main, publish packages, claim tests passed when not run, or broaden the
trust policy merely to demonstrate progress. If repository permissions or
build dependencies block work, report the exact failure and preserve all
verified progress on the branch.

## 14. Copyable prompt for a fresh session

> You are continuing implementation of ririv/efct, not starting a new
> project. Work on the existing experimental/lean-effect-backend branch
> and draft PR #1. Read docs/lean-backend-handoff.md in full, then inspect
> the current branch and repository instructions. This document is the
> complete context; no earlier chat is required.
>
> The agreed architecture is existing CPython/ECMAScript frontends and
> existing protocol AST/Python HIR + the current Rust static analyzer as
> fast path + Lean 4 directly as a supplemental proof backend. Do not
> replace existing IR or add a second parser. Use a typed semantic view
> derived from existing HIR only where required. Do not depend on Anneal
> for Python analysis. Keep the existing effect/partial contracts, runtime
> checks and fail-closed policy.
>
> Actually implement and test M0 through M3 in order as feasible: establish
> both baselines, repair the initial integer guard experiment, implement
> a structured reusable proof boundary, expand proof precision for
> meaningful Python examples, and close the identified trust/CI/runtime
> gaps. Use real Lean and supported Rust/Python tooling. Prefer changes
> that remove conservative false rejections without allowing violations.
> Do not stop at a design memo or merely report that a branch exists.
>
> Record reproducible tests, actual results and remaining risks in commits
> and PR #1. Keep it draft pending soundness review. If blocked, document
> exactly what was tried and what the next developer must do. Continue
> broader HIR semantics, termination, heap reasoning and TS/JS only in
> separately justified increments after the foundation is sound.
