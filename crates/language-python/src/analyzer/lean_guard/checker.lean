import Lean.Elab.BuiltinCommand
import Lean.Elab.Tactic.Omega
import Lean.Data.Json
import Lean.Util.CollectAxioms

set_option warningAsError true
set_option Elab.async false
set_option maxHeartbeats 100000

namespace EfctProof

open Lean Meta Elab

inductive Arithmetic where
  | add | subtract | multiply

inductive Relation where
  | equal | notEqual | less | lessEqual | greater | greaterEqual

inductive Integer where
  | parameter (symbol : Nat)
  | literal (value : Int)
  | negate (operand : Integer)
  | binary (left : Integer) (operator : Arithmetic) (right : Integer)

inductive Goal where
  | compare (left : Integer) (relation : Relation) (right : Integer)
  | tupleBounds (index : Integer) (length : Nat)
  | and (left right : Goal)
  | or (left right : Goal)
  | not (goal : Goal)
  | constant (value : Bool)

private def decodeArithmetic : String → Except String Arithmetic
  | "add" => pure .add
  | "subtract" => pure .subtract
  | "multiply" => pure .multiply
  | _ => throw "Unknown integer operator"

private def decodeRelation : String → Except String Relation
  | "equal" => pure .equal
  | "not_equal" => pure .notEqual
  | "less" => pure .less
  | "less_equal" => pure .lessEqual
  | "greater" => pure .greater
  | "greater_equal" => pure .greaterEqual
  | _ => throw "Unknown integer relation"

private partial def decodeInteger (json : Json) : Except String Integer := do
  let args ← json.getObjVal? "args"
  match ← json.getObjValAs? String "kind" with
  | "parameter" => return .parameter (← args.getNat?)
  | "literal" =>
    let some value := (← args.getStr?).toInt?
      | throw "Invalid integer literal"
    return .literal value
  | "negate" => return .negate (← decodeInteger args)
  | "binary" =>
    let #[left, operator, right] ← args.getArr?
      | throw "Expected two integer operands and an operator"
    return .binary (← decodeInteger left) (← decodeArithmetic (← operator.getStr?))
      (← decodeInteger right)
  | _ => throw "Unknown integer term"

private partial def decodeGoal (json : Json) : Except String Goal := do
  let args ← json.getObjVal? "args"
  let kind ← json.getObjValAs? String "kind"
  match kind with
  | "compare" =>
    let #[left, relation, right] ← args.getArr?
      | throw "Expected two integer operands and a relation"
    return .compare (← decodeInteger left) (← decodeRelation (← relation.getStr?))
      (← decodeInteger right)
  | "tuple_bounds" =>
    let #[index, length] ← args.getArr?
      | throw "Expected an index and a tuple length"
    return .tupleBounds (← decodeInteger index) (← length.getNat?)
  | "and" | "or" =>
    let #[left, right] ← args.getArr?
      | throw "Expected two logical operands"
    let left ← decodeGoal left
    let right ← decodeGoal right
    return if kind == "and" then .and left right else .or left right
  | "not" => return .not (← decodeGoal args)
  | "constant" => return .constant (← args.getBool?)
  | _ => throw "Unknown proof goal"

private def digest (value : String) : Bool :=
  value.length == 64 && value.toList.all (fun ch =>
    ('0' ≤ ch && ch ≤ '9') || ('a' ≤ ch && ch ≤ 'f'))

private def decodeSpan (json : Json) : Except String Unit := do
  let startLine ← json.getObjValAs? Nat "start_line"
  let startByte ← json.getObjValAs? Nat "start_utf8_byte"
  let endLine ← json.getObjValAs? Nat "end_line"
  let endByte ← json.getObjValAs? Nat "end_utf8_byte"
  unless startLine > 0 && (startLine < endLine || (startLine == endLine && startByte ≤ endByte)) do
    throw "Invalid source span"

private def decodePredicate (json : Json) : Except String Goal := do
  decodeSpan (← json.getObjVal? "span")
  decodeGoal (← json.getObjVal? "goal")

private def decodeObligation (payload : String) :
    Except String (List Nat × Array (Goal × Bool) × Goal) := do
  let json ← Json.parse payload
  unless (← json.getObjValAs? Nat "version") == 1 do
    throw "Unknown Efct proof protocol"
  unless digest (← json.getObjValAs? String "source_sha256") do
    throw "Invalid source digest"
  decodeSpan (← json.getObjVal? "function_span")
  let symbols ← json.getObjValAs? (List Nat) "symbols"
  unless symbols.length ≤ 64 && symbols.eraseDups == symbols do
    throw "Invalid integer symbols"
  let assumptions ← json.getObjValAs? (Array Json) "assumptions"
  unless assumptions.size ≤ 8 do
    throw "Too many proof assumptions"
  let facts ← assumptions.mapM fun item => do
    return (← decodePredicate (← item.getObjVal? "predicate"), ← item.getObjValAs? Bool "is_true")
  return (symbols, facts, ← decodePredicate (← json.getObjVal? "target"))

private def intExpr (symbols : List (Nat × Expr)) : Integer → MetaM Expr
  | .parameter index =>
    match symbols.lookup index with
    | some bound => pure bound
    | none => throwError "Unbound integer symbol {index}"
  | .literal value => pure (mkIntLit value)
  | .negate operand => do mkAppM ``Neg.neg #[← intExpr symbols operand]
  | .binary left operator right => do
    let op := match operator with
      | .add => ``HAdd.hAdd
      | .subtract => ``HSub.hSub
      | .multiply => ``HMul.hMul
    mkAppM op #[← intExpr symbols left, ← intExpr symbols right]

private def goalExpr (symbols : List (Nat × Expr)) : Goal → MetaM Expr
  | .compare left relation right => do
    let left ← intExpr symbols left
    let right ← intExpr symbols right
    match relation with
    | .equal => mkEq left right
    | .notEqual => return mkNot (← mkEq left right)
    | .less => mkAppM ``LT.lt #[left, right]
    | .lessEqual => mkAppM ``LE.le #[left, right]
    | .greater => mkAppM ``LT.lt #[right, left]
    | .greaterEqual => mkAppM ``LE.le #[right, left]
  | .tupleBounds index length => do
    let index ← intExpr symbols index
    let lower ← mkAppM ``LE.le #[mkIntLit (-Int.ofNat length), index]
    let upper ← mkAppM ``LT.lt #[index, mkIntLit (Int.ofNat length)]
    return mkApp2 (mkConst ``And) lower upper
  | .and left right => return mkApp2 (mkConst ``And) (← goalExpr symbols left) (← goalExpr symbols right)
  | .or left right => return mkApp2 (mkConst ``Or) (← goalExpr symbols left) (← goalExpr symbols right)
  | .not goal => return mkNot (← goalExpr symbols goal)
  | .constant value => pure (mkConst (if value then ``True else ``False))

private def withSymbols (indices : List Nat) (symbols : List (Nat × Expr))
    (build : List (Nat × Expr) → MetaM Expr) : MetaM Expr :=
  match indices with
  | [] => build symbols.reverse
  | index :: rest =>
    withLocalDeclD (Name.mkSimple s!"v{index}") (mkConst ``Int) fun bound =>
      withSymbols rest ((index, bound) :: symbols) build

private def expected (payload : String) : MetaM Expr := do
  let .ok (indices, assumptions, goal) := decodeObligation payload
    | throwError "Invalid Efct proof request"
  withSymbols indices [] fun symbols => do
    let target ← goalExpr symbols goal
    let premises ← assumptions.mapM fun (assumption, polarity) => do
      let prop ← goalExpr symbols assumption
      return if polarity then prop else mkNot prop
    let close := fun prop => do
      let conclusion := premises.foldr (fun hypothesis body =>
        mkForall Name.anonymous .default hypothesis body) prop
      mkForallFVars (symbols.map Prod.snd).toArray conclusion
    let yes ← close target
    let no ← close (mkNot target)
    return mkApp2 (mkConst ``Or) yes (mkApp2 (mkConst ``Or) no (mkConst ``True))

private theorem squareNonnegative (n : Int) : 0 ≤ n * n := by
  have nonnegative := Int.sq_nonneg n
  rw [Int.pow_succ, Int.pow_one] at nonnegative
  exact nonnegative

private partial def squareFactors (expr : Expr) (factors : Array Expr) : MetaM (Array Expr) := do
  if factors.size >= 8 then
    return factors
  let expr := expr.consumeMData
  let factors := if expr.isAppOfArity ``HMul.hMul 6 then
    let factor := expr.appArg!
    if factor == expr.appFn!.appArg! && !factor.hasLooseBVars && !factors.contains factor then
      factors.push factor
    else factors
  else factors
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

elab "efct_obligation" payload:str : term => expected payload.getString

elab "efct_audit" payload:str id:str : command => Command.liftTermElabM do
  unless digest id.getString do
    throwError "Invalid Efct obligation digest"
  let .thmInfo theoremInfo ← getConstInfo `efct_guard
    | throwError "Expected a kernel-checked theorem"
  unless theoremInfo.type.isConstOf `efct_expected do
    throwError "Unexpected theorem type"
  let .defnInfo definition ← getConstInfo `efct_expected
    | throwError "Expected a defined obligation"
  unless ← isDefEq definition.value (← expected payload.getString) do
    throwError "The theorem did not check the requested obligation"
  let axioms ← collectAxioms `efct_guard
  unless axioms.all (fun name => name == ``propext || name == ``Quot.sound) do
    throwError "Unapproved axioms: {axioms}"
  let value := theoremInfo.value
  let head := value.getAppFn
  let outcome ←
    if head.isConstOf ``Or.inl then
      pure "proved_true"
    else if head.isConstOf ``Or.inr then
      let alternative := value.appArg!.getAppFn
      if alternative.isConstOf ``Or.inl then pure "proved_false"
      else if alternative.isConstOf ``Or.inr then pure "unknown"
      else throwError "Unexpected alternative proof constructor"
    else throwError "Unexpected proof constructor"
  IO.println (Json.mkObj [
    ("version", toJson (1 : Nat)),
    ("request_sha256", toJson id.getString),
    ("lean_revision", toJson Lean.githash),
    ("outcome", toJson outcome)
  ]).compress

end EfctProof
