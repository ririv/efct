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
  | int | bool | tuple (members : List Kind)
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
  | emptyTuple
  | tupleCons (head tail : Term)
  | subscript (tuple index : Term)
  | length (tuple : Term)
  | slot (index : Nat)
  | bind (index : Nat) (argument body : Term)
  | sequence (first next : Term)
  | console
  deriving ToExpr

inductive Value where
  | int (value : Int)
  | bool (value : Bool)
  | tuple (values : List Value)

def Value.asInt : Value → Option Int
  | .int value => some value
  | _ => none

def Value.asBool : Value → Option Bool
  | .bool value => some value
  | _ => none

def Value.asTuple : Value → Option (List Value)
  | .tuple values => some values
  | _ => none

-- Normalize negative Python indices before looking up a tuple element.
def Value.atOffset : List Value → Int → Option Value
  | [], _ => none
  | first :: rest, offset => if offset = 0 then some first else atOffset rest (offset - 1)

def Value.subscript (values : List Value) (index : Int) : Option Value :=
  atOffset values (if index < 0 then index + Int.ofNat values.length else index)

def extend (locals : Nat → Option Value) (index : Nat) (value : Value) : Nat → Option Value :=
  fun slot => if slot = index then some value else locals slot

attribute [simp] Value.asInt Value.asBool Value.asTuple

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

-- A successful evaluation returns normally without a modeled external effect.
-- Reaching a console operation deliberately stops the pure-normal evaluation.
def Term.eval (input : Nat → Int) (locals : Nat → Option Value) : Term → Option Value
  | .integer value => some (.int value)
  | .boolean value => some (.bool value)
  | .parameter index => some (.int (input index))
  | .negate operand => ((operand.eval input locals).bind Value.asInt).bind fun value =>
      some (.int (-value))
  | .arithmetic operator left right =>
      ((left.eval input locals).bind Value.asInt).bind fun lhs =>
        ((right.eval input locals).bind Value.asInt).bind fun rhs =>
          operator.eval lhs rhs
  | .compare relation left right =>
      ((left.eval input locals).bind Value.asInt).bind fun lhs =>
        ((right.eval input locals).bind Value.asInt).bind fun rhs =>
          some (.bool (relation.eval lhs rhs))
  | .branch condition yes no =>
      ((condition.eval input locals).bind Value.asBool).bind fun truth =>
        if truth then yes.eval input locals else no.eval input locals
  | .emptyTuple => some (.tuple [])
  | .tupleCons head tail =>
      (head.eval input locals).bind fun value =>
        ((tail.eval input locals).bind Value.asTuple).bind fun rest =>
          some (.tuple (value :: rest))
  | .subscript tuple index =>
      ((tuple.eval input locals).bind Value.asTuple).bind fun values =>
        ((index.eval input locals).bind Value.asInt).bind fun offset =>
          Value.subscript values offset
  | .length tuple =>
      ((tuple.eval input locals).bind Value.asTuple).bind fun values =>
        some (.int (Int.ofNat values.length))
  | .slot index => locals index
  | .bind index argument body =>
      (argument.eval input locals).bind fun value =>
        body.eval input (extend locals index value)
  | .sequence first next => (first.eval input locals).bind fun _ => next.eval input locals
  | .console => none

def Total (program : Term) : Prop :=
  ∀ input : Nat → Int, (program.eval input (fun _ => none)).isSome = true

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

private abbrev Symbols := List (String × (Kind × Term))

private def expect (expected : Kind) (value : Kind × Term) : Except String Term :=
  if value.1 == expected then pure value.2 else throw "Unexpected expression type"

private def booleanChain (isAnd : Bool) : List Term → Term
  | [] => .boolean isAnd
  | [last] => last
  | first :: rest =>
      if isAnd then .branch first (booleanChain isAnd rest) (.boolean false)
      else .branch first (.boolean true) (booleanChain isAnd rest)

private def kindOf (json : Json) : Except String String :=
  json.getObjValAs? String "kind"

private def loadedName (json : Json) : Except String String := do
  unless (← kindOf json) == "name" && (← json.getObjValAs? String "context") == "load" do
    throw "Expected a name read"
  json.getObjValAs? String "identifier"

private def annotation (fuel : Nat) (json : Json) : Except String Kind := do
  let fuel + 1 := fuel | throw "AST annotation is too deep"
  match ← kindOf json with
  | "name" =>
    match ← loadedName json with
    | "int" => pure .int
    | "bool" => pure .bool
    | _ => throw "Unsupported type annotation"
  | "subscript" =>
    unless (← loadedName (← json.getObjVal? "value")) == "tuple"
        && (← json.getObjValAs? String "context") == "load" do
      throw "Expected a fixed tuple type"
    let slice ← json.getObjVal? "slice"
    let elements ←
      if (← kindOf slice) == "tuple" then slice.getObjValAs? (List Json) "elements"
      else pure [slice]
    unless elements.length <= 16 do
      throw "Tuple type is too large"
    return .tuple (← elements.mapM (annotation fuel))
  | _ => throw "Unsupported type annotation"

private def parameters (function : Json) : Except String (List (String × Kind)) := do
  let arguments ← function.getObjVal? "parameters"
  unless (← arguments.getObjVal? "variable") == .null
      && (← arguments.getObjVal? "keyword_variadic") == .null
      && (← arguments.getObjValAs? (Array Json) "keyword_only").isEmpty do
    throw "Unsupported parameter shape"
  let positional ← arguments.getObjValAs? (List Json) "positional_only"
  let positional := positional ++ (← arguments.getObjValAs? (List Json) "positional")
  unless positional.length <= 16 do
    throw "Too many parameters"
  let entries ← positional.mapM fun parameter => do
    return (← parameter.getObjValAs? String "name", ← annotation 8 (← parameter.getObjVal? "annotation"))
  let names := entries.map Prod.fst
  unless names.eraseDups == names do
    throw "Duplicate parameter"
  return entries

private def symbolicValue (kind : Kind) : StateM Nat Term :=
  match kind with
  | .int | .bool => do
    let index ← get
    modify (· + 1)
    let value := Term.parameter index
    return if kind == .int then value else .compare .notEqual value (.integer 0)
  | .tuple members => do
    let terms ← members.mapM symbolicValue
    return terms.foldr Term.tupleCons .emptyTuple

-- Direct calls require a module layout with no executable rebinding of
-- local definitions. Runtime dependency identity is also checked by Efct.
private def stableName (items : List Json) (name : String) : Except String Unit := do
  for item in items do
    match ← kindOf item with
    | "function" => pure ()
    | "import" | "import_from" =>
      let kind ← kindOf item
      if kind == "import_from" then
        unless (← item.getObjValAs? Nat "level") == 0
            && ["efct", "__future__", "typing"].contains (← item.getObjValAs? String "module") do
          throw "Unsupported import in callable AST module"
      for imported in ← item.getObjValAs? (List Json) "names" do
        let importedName ← imported.getObjValAs? String "name"
        let alias ← imported.getObjValAs? (Option String) "alias"
        if kind == "import" && !["efct", "typing"].contains importedName then
          throw "Unsupported import in callable AST module"
        if importedName == "*" || alias.getD importedName == name then
          throw "Function name can be shadowed by an import"
    | "statement" =>
      let statement ← item.getObjVal? "statement"
      let value ← statement.getObjVal? "value"
      unless (← kindOf statement) == "expression" && (← kindOf value) == "constant"
          && (← kindOf (← value.getObjVal? "value")) == "str" do
        throw "Unsupported module statement in callable AST module"
    | _ => throw "Unsupported module item in callable AST module"

private structure Context where
  items : List Json
  symbols : Symbols
  activeFunctions : List String
  builtinLen : Bool

private def constantIndex : Term → Option Int
  | .integer value => some value
  | .negate value => (constantIndex value).map Neg.neg
  | _ => none

private def memberKind (members : List Kind) (index : Term) : Except String Kind := do
  if let some integer := constantIndex index then
    let offset := if integer < 0 then integer + Int.ofNat members.length else integer
    unless offset ≥ 0 do
      throw "Negative tuple index is out of bounds"
    let some kind := members[offset.toNat]? | throw "Tuple index is out of bounds"
    return kind
  let first :: _ := members | throw "Cannot dynamically index an empty tuple"
  unless members.all (· == first) do
    throw "Dynamic tuple indices require homogeneous elements"
  return first

mutual
private partial def decodeTerm (context : Context) (fuel : Nat) (json : Json) :
    Except String (Kind × Term) := do
  let fuel + 1 := fuel | throw "AST expression is too deep"
  let child := fun field => do decodeTerm context fuel (← json.getObjVal? field)
  match ← kindOf json with
  | "constant" =>
    let literal ← json.getObjVal? "value"
    match ← kindOf literal with
    | "int" =>
      let some value := (← literal.getObjValAs? String "value").toInt?
        | throw "Invalid integer literal"
      return (.int, .integer value)
    | "bool" => return (.bool, .boolean (← literal.getObjValAs? Bool "value"))
    | _ => throw "Unsupported constant"
  | "name" =>
    let some value := context.symbols.lookup (← loadedName json)
      | throw "Expected a declared parameter"
    return value
  | "tuple" =>
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected a tuple expression"
    let elements ← json.getObjValAs? (List Json) "elements"
    unless elements.length <= 16 do
      throw "Tuple is too large"
    let values ← elements.mapM (decodeTerm context fuel)
    return (.tuple (values.map Prod.fst), (values.map Prod.snd).foldr Term.tupleCons .emptyTuple)
  | "subscript" =>
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected to read a tuple element"
    let (.tuple members, tuple) ← child "value" | throw "Expected a fixed tuple"
    let index ← expect .int (← child "slice")
    return (← memberKind members index, .subscript tuple index)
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
      (← expect .int (← decodeTerm context fuel right)))
  | "boolean" =>
    let operator ← json.getObjValAs? String "operator"
    unless operator == "and" || operator == "or" do
      throw "Unsupported boolean operator"
    let values ← json.getObjValAs? (List Json) "values"
    unless values.length >= 2 && values.length <= 16 do
      throw "Unsupported number of boolean operands"
    let terms ← values.mapM fun value => do expect .bool (← decodeTerm context fuel value)
    return (.bool, booleanChain (operator == "and") terms)
  | "conditional" =>
    let condition ← expect .bool (← child "condition")
    let (kind, yes) ← child "then_value"
    return (kind, .branch condition yes (← expect kind (← child "else_value")))
  | "call" =>
    let name ← loadedName (← json.getObjVal? "callee")
    unless (← json.getObjValAs? (Array Json) "keywords").isEmpty do
      throw "Keyword arguments are unsupported"
    if (context.symbols.lookup name).isSome then
      throw "Callable parameters are unsupported"
    let args ← json.getObjValAs? (List Json) "arguments"
    unless args.length <= 16 do
      throw "Too many call arguments"
    let values ← args.mapM (decodeTerm context fuel)
    let functions := context.items.filter fun item =>
      (kindOf item).toOption == some "function" && (item.getObjValAs? String "name").toOption == some name
    stableName context.items name
    if name == "len" && functions.isEmpty && context.builtinLen then
      let [(.tuple _, tuple)] := values | throw "Expected len of a fixed tuple"
      return (.int, .length tuple)
    let [function] := functions | throw "Expected a unique same-module call target"
    if context.activeFunctions.contains name || context.activeFunctions.length >= 5 then
      throw "Recursive or deeply nested call"
    let formals ← parameters function
    unless values.length == formals.length do
      throw "Expected every argument explicitly"
    let arguments ← (values.zip formals).mapM fun (value, (_, kind)) => expect kind value
    let firstSlot := context.activeFunctions.length * 16
    let symbols := formals.zipIdx.map fun ((parameter, kind), index) =>
      (parameter, (kind, Term.slot (firstSlot + index)))
    let callee := { context with symbols := symbols, activeFunctions := name :: context.activeFunctions }
    let kind ← annotation 8 (← function.getObjVal? "returns")
    let some body ← decodeBlock callee kind fuel (← function.getObjValAs? (List Json) "body") none
      | throw "Callee can fall through without returning"
    let program := arguments.zipIdx.foldr (fun (arg, index) body =>
      Term.bind (firstSlot + index) arg body) body
    return (kind, program)
  | _ => throw "Unsupported AST expression"

private partial def decodeBlock (context : Context) (kind : Kind) (fuel : Nat)
    (statements : List Json) (otherwise : Option Term) : Except String (Option Term) := do
  let fuel + 1 := fuel | throw "AST block is too deep"
  let statement :: rest := statements | return otherwise
  match ← kindOf statement with
  | "return" =>
    unless rest.isEmpty do
      throw "Unsupported statements after return"
    return some (← expect kind (← decodeTerm context 32 (← statement.getObjVal? "value")))
  | "if" =>
    let tail ← decodeBlock context kind fuel rest otherwise
    let decodeArm := fun field => do
      let some program ← decodeBlock context kind fuel
          (← statement.getObjValAs? (List Json) field) tail
        | throw "Branch can fall through without returning"
      return program
    let condition ← expect .bool (← decodeTerm context 32 (← statement.getObjVal? "condition"))
    return some (.branch condition (← decodeArm "body") (← decodeArm "otherwise"))
  | "expression" =>
    let value ← statement.getObjVal? "value"
    let isPrint := (kindOf value).toOption == some "call"
      && ((value.getObjVal? "callee").bind loadedName).toOption == some "print"
    if isPrint then
      -- Even evaluation of a print argument is outside this branch's proof
      -- if the program cannot reach the statement at all.
      return some .console
    let (_, first) ← decodeTerm context 32 value
    let some next ← decodeBlock context kind fuel rest otherwise
      | throw "Function can fall through without returning"
    return some (.sequence first next)
  | "pass" => decodeBlock context kind fuel rest otherwise
  | _ => throw "Unsupported AST statement"
end

private def decodeProgram (payload : String) : Except String Term := do
  let request ← Json.parse payload
  unless (← request.getObjValAs? Nat "version") == 2 do
    throw "Unknown AST proof protocol"
  let span ← request.getObjVal? "function_span"
  let ast ← Json.parse (← request.getObjValAs? String "ast")
  unless (← ast.getObjValAs? Nat "protocol_version") == 1 do
    throw "Unknown Python AST protocol"
  let language ← ast.getObjVal? "language"
  unless (← kindOf language) == "python"
      && (← language.getObjValAs? String "implementation") == "cpython" do
    throw "Expected CPython AST"
  let #[3, minor, _] ← language.getObjValAs? (Array Nat) "version"
    | throw "Unexpected CPython version"
  unless minor == 13 || minor == 14 do
    throw "Unsupported CPython version"
  let root ← language.getObjVal? "root"
  unless (← kindOf root) == "module" do
    throw "Expected a module AST"
  let items ← root.getObjValAs? (List Json) "items"
  let functions := items.filter fun item =>
    (kindOf item).toOption == some "function" && (item.getObjVal? "span").toOption == some span
  let [function] := functions | throw "Expected a unique source function"
  let formals ← parameters function
  let name ← function.getObjValAs? String "name"
  let build : StateM Nat Symbols := formals.mapM fun (parameter, kind) => do
    return (parameter, (kind, ← symbolicValue kind))
  let (symbols, _) := build.run 0
  let builtinLen ← request.getObjValAs? Bool "builtin_len"
  let context : Context := {
    items := items
    symbols := symbols
    activeFunctions := [name]
    builtinLen := builtinLen
  }
  let kind ← annotation 8 (← function.getObjVal? "returns")
  let some body ← decodeBlock context kind 32 (← function.getObjValAs? (List Json) "body") none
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
