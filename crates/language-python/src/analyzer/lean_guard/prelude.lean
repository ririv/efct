import Lean.Data.Json
import Lean.Elab.BuiltinCommand
import Lean.Elab.Deriving.ToExpr
import Lean.Elab.Tactic.Omega
import Lean.Util.CollectAxioms

set_option warningAsError true
set_option Elab.async false
set_option maxHeartbeats 100000

namespace EfctArithmetic
open Lean Meta Elab

private theorem squareNonnegative (n : Int) : 0 ≤ n * n := by
  have nonnegative := Int.sq_nonneg n
  rw [Int.pow_succ, Int.pow_one] at nonnegative
  exact nonnegative

private partial def squareFactors (expr : Expr) (factors : Array Expr) : MetaM (Array Expr) := do
  if factors.size >= 8 then
    return factors
  let expr := expr.consumeMData
  let factors ← if expr.isAppOfArity ``HMul.hMul 6 then do
    let factor := expr.appArg!
    if factor == expr.appFn!.appArg! && !factor.hasLooseBVars && !factors.contains factor then
      if (← inferType factor).isConstOf ``Int then
        pure (factors.push factor)
      else pure factors
    else pure factors
  else pure factors
  expr.foldlM (fun found child => squareFactors child found) factors

elab "efct_squares" : tactic => do
  let goal ← Tactic.getMainGoal
  let factors ← goal.withContext do
    let mut factors ← squareFactors (← goal.getType) #[]
    for declaration in ← getLCtx do
      factors ← squareFactors declaration.type factors
    pure factors
  let extended ← factors.foldlM (fun current factor => current.withContext do
    let proof ← mkAppM ``squareNonnegative #[factor]
    return (← current.note `efct_square proof).2
  ) goal
  Tactic.replaceMainGoal [extended]

macro "efct_arithmetic" : tactic =>
  `(tactic| first
    | assumption
    | (intro hypothesis; exact hypothesis)
    | (constructor <;> omega)
    | omega
    | (efct_squares; omega))

end EfctArithmetic
