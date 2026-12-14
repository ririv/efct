# Lean backend development handoff

> Status: experimental / uncompiled at handoff. This is a work order for the
> next developer or coding agent with a real Rust, CPython and Lean environment.
> It is not a certification of the current implementation.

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

## 9. Suggested starting instruction for the next coding agent

> Continue the existing Lean backend draft PR in ririv/efct. Read this
> handoff and repository instructions, establish static-only and real
> Lean-enabled test baselines, fix the prototype's correctness and build
> problems, then add the necessary adversarial and runtime integration tests.
> Do not weaken fail-closed behavior, trust arbitrary Lean code, or expand
> the language subset until the proof-to-effect connection is sound. Report
> actual commands and results in the PR, and leave it in draft pending
> soundness review.
