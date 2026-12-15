import Lean.Data.Json
import Lean.Elab.BuiltinCommand
import Lean.Elab.Deriving.ToExpr
import Lean.Elab.Tactic.Omega
import Lean.Util.CollectAxioms

set_option warningAsError true
set_option Elab.async false
set_option maxHeartbeats 100000

namespace EfctAst
open Lean Meta Elab

inductive Kind where
  | int | bool
  deriving BEq

inductive Arithmetic where
  | add | subtract | multiply | floorDivide | modulo
  deriving ToExpr

inductive Relation where
  | equal | notEqual | less | lessEqual | greater | greaterEqual
  deriving ToExpr

-- A closed view of the original Python AST. Parameter slots denote exact Int values.
inductive Term where
  | integer (value : Int)
  | boolean (value : Bool)
  | parameter (slot : Nat)
  | negate (operand : Term)
  | arithmetic (operator : Arithmetic) (left right : Term)
  | compare (relation : Relation) (left right : Term)
  | branch (condition yes no : Term)
  deriving ToExpr

inductive Value where
  | int (value : Int)
  | bool (value : Bool)

def Value.asInt : Value → Option Int
  | .int value => some value
  | .bool _ => none

def Value.asBool : Value → Option Bool
  | .bool value => some value
  | .int _ => none

attribute [simp] Value.asInt Value.asBool

theorem bindIf (condition : Prop) [Decidable condition] (yes no : Option α)
    (next : α → Option β) :
    (if condition then yes else no).bind next =
      (if condition then yes.bind next else no.bind next) := by
  by_cases holds : condition <;> simp [holds]

theorem isSomeIf (condition : Prop) [Decidable condition] (yes no : Option α) :
    (if condition then yes else no).isSome =
      (if condition then yes.isSome else no.isSome) := by
  by_cases holds : condition <;> simp [holds]

def Arithmetic.eval (op : Arithmetic) (left right : Int) : Option Value :=
  match op with
  | .add => some (.int (left + right))
  | .subtract => some (.int (left - right))
  | .multiply => some (.int (left * right))
  | .floorDivide => if right = 0 then none else some (.int (Int.fdiv left right))
  | .modulo => if right = 0 then none else some (.int (Int.fmod left right))

def Relation.eval (relation : Relation) (left right : Int) : Bool :=
  match relation with
  | .equal => decide (left = right)
  | .notEqual => decide (left ≠ right)
  | .less => decide (left < right)
  | .lessEqual => decide (left ≤ right)
  | .greater => decide (left > right)
  | .greaterEqual => decide (left ≥ right)

def Term.eval (input : Nat → Int) : Term → Option Value
  | .integer value => some (.int value)
  | .boolean value => some (.bool value)
  | .parameter slot => some (.int (input slot))
  | .negate operand => ((operand.eval input).bind Value.asInt).bind fun value =>
      some (.int (-value))
  | .arithmetic operator left right =>
      ((left.eval input).bind Value.asInt).bind fun lhs =>
        ((right.eval input).bind Value.asInt).bind fun rhs =>
          operator.eval lhs rhs
  | .compare relation left right =>
      ((left.eval input).bind Value.asInt).bind fun lhs =>
        ((right.eval input).bind Value.asInt).bind fun rhs =>
          some (.bool (relation.eval lhs rhs))
  | .branch condition yes no =>
      ((condition.eval input).bind Value.asBool).bind fun truth =>
        if truth then yes.eval input else no.eval input

def Total (program : Term) : Prop :=
  ∀ input : Nat → Int, (program.eval input).isSome = true

private def decodeArithmetic : String → Except String Arithmetic
  | "add" => pure .add
  | "subtract" => pure .subtract
  | "multiply" => pure .multiply
  | "floor_divide" => pure .floorDivide
  | "modulo" => pure .modulo
  | _ => throw "Unsupported arithmetic operator"

private def decodeRelation : String → Except String Relation
  | "equal" => pure .equal
  | "not_equal" => pure .notEqual
  | "less" => pure .less
  | "less_equal" => pure .lessEqual
  | "greater" => pure .greater
  | "greater_equal" => pure .greaterEqual
  | _ => throw "Unsupported comparison"

private abbrev Symbols := List (String × Nat)

private def expect (expected : Kind) (value : Kind × Term) : Except String Term :=
  if value.1 == expected then pure value.2 else throw "Unexpected expression type"

private def booleanChain (isAnd : Bool) : List Term → Term
  | [] => .boolean isAnd
  | [last] => last
  | first :: rest =>
      if isAnd then .branch first (booleanChain isAnd rest) (.boolean false)
      else .branch first (.boolean true) (booleanChain isAnd rest)

private def decodeTerm (symbols : Symbols) (fuel : Nat) (json : Json) :
    Except String (Kind × Term) := do
  let fuel + 1 := fuel | throw "AST expression is too deep"
  let child := fun field => do decodeTerm symbols fuel (← json.getObjVal? field)
  match ← json.getObjValAs? String "kind" with
  | "constant" =>
    let literal ← json.getObjVal? "value"
    match ← literal.getObjValAs? String "kind" with
    | "int" =>
      let some value := (← literal.getObjValAs? String "value").toInt?
        | throw "Invalid integer literal"
      return (.int, .integer value)
    | "bool" => return (.bool, .boolean (← literal.getObjValAs? Bool "value"))
    | _ => throw "Unsupported constant"
  | "name" =>
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected to read a parameter"
    let some slot := symbols.lookup (← json.getObjValAs? String "identifier")
      | throw "Expected a declared integer parameter"
    return (.int, .parameter slot)
  | "unary" =>
    let operand ← child "operand"
    match ← json.getObjValAs? String "operator" with
    | "positive" => return (.int, ← expect .int operand)
    | "negative" => return (.int, .negate (← expect .int operand))
    | "not" => return (.bool, .branch (← expect .bool operand) (.boolean false) (.boolean true))
    | _ => throw "Unsupported unary operator"
  | "binary" =>
    let operator ← decodeArithmetic (← json.getObjValAs? String "operator")
    return (.int, .arithmetic operator (← expect .int (← child "left")) (← expect .int (← child "right")))
  | "compare" =>
    let #[operator] ← json.getObjValAs? (Array String) "operators"
      | throw "Expected a single comparison"
    let #[right] ← json.getObjValAs? (Array Json) "comparators"
      | throw "Expected one comparison operand"
    return (.bool, .compare (← decodeRelation operator) (← expect .int (← child "left"))
      (← expect .int (← decodeTerm symbols fuel right)))
  | "boolean" =>
    let operator ← json.getObjValAs? String "operator"
    unless operator == "and" || operator == "or" do
      throw "Unsupported boolean operator"
    let values ← json.getObjValAs? (List Json) "values"
    unless values.length >= 2 && values.length <= 16 do
      throw "Unsupported number of boolean operands"
    let terms ← values.mapM fun value => do expect .bool (← decodeTerm symbols fuel value)
    return (.bool, booleanChain (operator == "and") terms)
  | "conditional" =>
    let condition ← expect .bool (← child "condition")
    let (kind, yes) ← child "then_value"
    return (kind, .branch condition yes (← expect kind (← child "else_value")))
  | _ => throw "Unsupported AST expression"

private def decodeBlock (symbols : Symbols) (kind : Kind) (fuel : Nat)
    (statements : List Json) (otherwise : Option Term) : Except String (Option Term) := do
  let fuel + 1 := fuel | throw "AST block is too deep"
  let statement :: rest := statements | return otherwise
  match ← statement.getObjValAs? String "kind" with
  | "return" =>
    unless rest.isEmpty do
      throw "Unsupported statements after return"
    return some (← expect kind (← decodeTerm symbols 32 (← statement.getObjVal? "value")))
  | "if" =>
    let tail ← decodeBlock symbols kind fuel rest otherwise
    let decodeArm := fun field => do
      let some program ← decodeBlock symbols kind fuel
          (← statement.getObjValAs? (List Json) field) tail
        | throw "Branch can fall through without returning"
      return program
    let condition ← expect .bool (← decodeTerm symbols 32 (← statement.getObjVal? "condition"))
    return some (.branch condition (← decodeArm "body") (← decodeArm "otherwise"))
  | _ => throw "Unsupported AST statement"

private def annotation (json : Json) : Except String Kind := do
  unless (← json.getObjValAs? String "kind") == "name"
      && (← json.getObjValAs? String "context") == "load" do
    throw "Expected a scalar type annotation"
  match ← json.getObjValAs? String "identifier" with
  | "int" => pure .int
  | "bool" => pure .bool
  | _ => throw "Unsupported type annotation"

private def decodeProgram (payload : String) : Except String Term := do
  let request ← Json.parse payload
  unless (← request.getObjValAs? Nat "version") == 1 do
    throw "Unknown AST proof protocol"
  let span ← request.getObjVal? "function_span"
  let ast ← Json.parse (← request.getObjValAs? String "ast")
  unless (← ast.getObjValAs? Nat "protocol_version") == 1 do
    throw "Unknown Python AST protocol"
  let language ← ast.getObjVal? "language"
  unless (← language.getObjValAs? String "kind") == "python"
      && (← language.getObjValAs? String "implementation") == "cpython" do
    throw "Expected CPython AST"
  let #[3, minor, _] ← language.getObjValAs? (Array Nat) "version"
    | throw "Unexpected CPython version"
  unless minor == 13 || minor == 14 do
    throw "Unsupported CPython version"
  let root ← language.getObjVal? "root"
  unless (← root.getObjValAs? String "kind") == "module" do
    throw "Expected a module AST"
  let items ← root.getObjValAs? (List Json) "items"
  let functions := items.filter fun item =>
    (item.getObjValAs? String "kind").toOption == some "function" && (item.getObjVal? "span").toOption == some span
  let [function] := functions | throw "Expected a unique source function"
  let arguments ← function.getObjVal? "parameters"
  unless (← arguments.getObjVal? "variable") == .null
      && (← arguments.getObjVal? "keyword_variadic") == .null
      && (← arguments.getObjValAs? (Array Json) "keyword_only").isEmpty do
    throw "Unsupported parameter shape"
  let positional ← arguments.getObjValAs? (List Json) "positional_only"
  let positional := positional ++ (← arguments.getObjValAs? (List Json) "positional")
  unless positional.length <= 16 do
    throw "Too many parameters"
  let names ← positional.mapM fun parameter => do
    unless (← annotation (← parameter.getObjVal? "annotation")) == .int do
      throw "Expected exact integer parameters"
    parameter.getObjValAs? String "name"
  unless names.eraseDups == names do
    throw "Duplicate parameter"
  let kind ← annotation (← function.getObjVal? "returns")
  let some body ← decodeBlock (names.zipIdx) kind 32 (← function.getObjValAs? (List Json) "body") none
    | throw "Function can fall through without returning"
  return body

private def programExpr (payload : String) : MetaM Expr :=
  match decodeProgram payload with
  | .ok program => pure (toExpr program)
  | .error message => throwError "{message}"

elab "efct_decode_ast" payload:str : term => programExpr payload.getString

elab "efct_audit_ast" payload:str id:str : command => Command.liftTermElabM do
  let target := mkApp (mkConst ``Total) (← programExpr payload.getString)
  let .thmInfo theoremInfo ← getConstInfo `efct_ast_total
    | throwError "Expected a kernel-checked theorem"
  unless ← isDefEq theoremInfo.type target do
    throwError "Unexpected AST totality theorem"
  let axioms ← collectAxioms `efct_ast_total
  unless axioms.all (fun name => name == ``propext || name == ``Quot.sound) do
    throwError "Unapproved axioms: {axioms}"
  IO.println (Json.mkObj [
    ("version", toJson (1 : Nat)),
    ("request_sha256", toJson id.getString),
    ("lean_revision", toJson Lean.githash),
    ("outcome", toJson "proved_true")
  ]).compress

end EfctAst
