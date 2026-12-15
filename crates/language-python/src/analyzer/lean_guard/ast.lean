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

inductive SequenceKind where
  | text | bytes
  deriving BEq, ToExpr

inductive Kind where
  | int | bool | unit | sequence (kind : SequenceKind) | tuple (members : List Kind)
  | variadic (element : Kind)
  deriving BEq, ToExpr

inductive Arithmetic where
  | add | subtract | multiply | floorDivide | modulo
  deriving ToExpr

inductive Relation where
  | equal | notEqual | less | lessEqual | greater | greaterEqual
  deriving ToExpr

inductive ExceptionKind where
  | zeroDivision | index
  deriving ToExpr

def ExceptionKind.matches : ExceptionKind → ExceptionKind → Bool
  | .zeroDivision, .zeroDivision | .index, .index => true
  | _, _ => false

inductive Failure where
  | raised (exception : ExceptionKind)
  | console | assertion | loopLimit | fallthrough | invalidValue

def Failure.matches : Failure → ExceptionKind → Bool
  | .raised actual, expected => actual.matches expected
  | _, _ => false

abbrev Eval := Except Failure

structure Inputs where
  integer : Nat → Int
  units : Nat → List Nat
  tupleLength : Nat → Nat
  tupleInteger : Nat → Nat → Int
  tupleUnits : Nat → Nat → List Nat

-- A closed view of the original Python AST over exact runtime data types.
inductive Term where
  | integer (value : Int)
  | boolean (value : Bool)
  | unit
  | parameter (slot : Nat)
  | sequenceParameter (kind : SequenceKind) (slot : Nat)
  | sequenceLiteral (kind : SequenceKind) (units : List Nat)
  | tupleParameter (kind : Kind) (slot : Nat)
  | concatenate (left right : Term)
  | negate (operand : Term)
  | arithmetic (operator : Arithmetic) (left right : Term)
  | compare (relation : Relation) (left right : Term)
  | branch (condition yes no : Term)
  | emptyTuple
  | tupleCons (head tail : Term)
  | subscript (tuple index : Term)
  | tupleElement (tuple : Term) (position : Nat)
  | length (tuple : Term)
  | slot (index : Nat)
  | bind (index : Nat) (argument body : Term)
  | sequence (first next : Term)
  | handle (exception : ExceptionKind) (body handler : Term)
  | console
  | assertionFailure
  | loopLimit
  | fallthrough
  deriving ToExpr

inductive Value where
  | int (value : Int)
  | bool (value : Bool)
  | unit
  | immutableSequence (kind : SequenceKind) (units : List Nat)
  | tuple (values : List Value)
  | variadic (kind : Kind) (length : Nat) (integer : Nat → Int) (units : Nat → List Nat)

def Value.tupleElement (kind : Kind) (integer : Int) (units : List Nat) : Eval Value :=
  match kind with
  | .int => .ok (.int integer)
  | .bool => .ok (.bool (decide (integer ≠ 0)))
  | .unit => .ok .unit
  | .sequence kind => .ok (.immutableSequence kind units)
  | _ => .error .invalidValue

def Value.asInt : Value → Eval Int
  | .int value => .ok value
  | _ => .error .invalidValue

def Value.asBool : Value → Eval Bool
  | .bool value => .ok value
  | _ => .error .invalidValue

def Value.asTuple : Value → Eval (List Value)
  | .tuple values => .ok values
  | _ => .error .invalidValue

def Value.length : Value → Eval Value
  | .tuple values => .ok (.int (Int.ofNat values.length))
  | .immutableSequence _ units => .ok (.int (Int.ofNat units.length))
  | .variadic _ length _ _ => .ok (.int (Int.ofNat length))
  | _ => .error .invalidValue

def Value.concatenate : Value → Value → Eval Value
  | .immutableSequence .text first, .immutableSequence .text second =>
      .ok (.immutableSequence .text (first ++ second))
  | .immutableSequence .bytes first, .immutableSequence .bytes second =>
      .ok (.immutableSequence .bytes (first ++ second))
  | _, _ => .error .invalidValue

-- Normalize negative Python indices before looking up a tuple element.
def Value.atOffset : List Value → Int → Eval Value
  | [], _ => .error (.raised .index)
  | first :: rest, offset => if offset = 0 then .ok first else atOffset rest (offset - 1)

def signedOffset (length : Nat) (index : Int) : Int :=
  if index < 0 then index + Int.ofNat length else index

def Value.subscript : Value → Int → Eval Value
  | .tuple values, index => atOffset values (signedOffset values.length index)
  | .variadic kind length integer units, index =>
      let offset := signedOffset length index
      if -(Int.ofNat length) ≤ index then
        if index < Int.ofNat length then tupleElement kind (integer offset.toNat) (units offset.toNat)
        else .error (.raised .index)
      else .error (.raised .index)
  | _, _ => .error .invalidValue

def Value.atPosition : List Value → Nat → Eval Value
  | [], _ => .error .invalidValue
  | first :: _, 0 => .ok first
  | _ :: rest, index + 1 => atPosition rest index

def extend (locals : Nat → Eval Value) (index : Nat) (value : Value) : Nat → Eval Value :=
  fun slot => if slot = index then .ok value else locals slot

attribute [simp] Value.asInt Value.asBool Value.asTuple

def Eval.completed : Eval α → Bool
  | .ok _ => true
  | .error _ => false

def Eval.handle (exception : ExceptionKind) (handler : Eval α) : Eval α → Eval α
  | .error failure => if failure.matches exception then handler else .error failure
  | .ok value => .ok value

theorem bindOk (value : α) (next : α → Eval β) : (Except.ok value).bind next = next value := rfl

theorem bindError (failure : Failure) (next : α → Eval β) :
    (Except.error failure).bind next = .error failure := rfl

theorem handleOk (exception : ExceptionKind) (handler : Eval α) (value : α) :
    Eval.handle exception handler (.ok value) = .ok value := rfl

theorem handleError (exception : ExceptionKind) (handler : Eval α) (failure : Failure) :
    Eval.handle exception handler (.error failure) =
      (if failure.matches exception then handler else .error failure) := rfl

theorem completedOk (value : α) : Eval.completed (.ok value) = true := rfl

theorem completedError (failure : Failure) (α : Type) :
    Eval.completed (.error failure : Eval α) = false := rfl

theorem bindIf (condition : Prop) [Decidable condition] (yes no : Eval α)
    (next : α → Eval β) :
    (if condition then yes else no).bind next =
      (if condition then yes.bind next else no.bind next) := by
  by_cases holds : condition <;> simp [holds]

theorem completedIf (condition : Prop) [Decidable condition] (yes no : Eval α) :
    Eval.completed (if condition then yes else no) =
      (if condition then Eval.completed yes else Eval.completed no) := by
  by_cases holds : condition <;> simp [holds]

theorem handleIf (condition : Prop) [Decidable condition] (yes no handler : Eval α)
    (exception : ExceptionKind) :
    Eval.handle exception handler (if condition then yes else no) =
      (if condition then Eval.handle exception handler yes else Eval.handle exception handler no) := by
  by_cases holds : condition <;> simp [holds]

def Arithmetic.eval (op : Arithmetic) (left right : Int) : Eval Value :=
  match op with
  | .add => .ok (.int (left + right))
  | .subtract => .ok (.int (left - right))
  | .multiply => .ok (.int (left * right))
  | .floorDivide => if right = 0 then .error (.raised .zeroDivision) else .ok (.int (Int.fdiv left right))
  | .modulo => if right = 0 then .error (.raised .zeroDivision) else .ok (.int (Int.fmod left right))

def Relation.eval (relation : Relation) (left right : Int) : Bool :=
  match relation with
  | .equal => decide (left = right)
  | .notEqual => decide (left ≠ right)
  | .less => decide (left < right)
  | .lessEqual => decide (left ≤ right)
  | .greater => decide (left > right)
  | .greaterEqual => decide (left ≥ right)

def compareUnits : List Nat → List Nat → Ordering
  | [], [] => .eq
  | [], _ :: _ => .lt
  | _ :: _, [] => .gt
  | left :: rest, right :: tail =>
      if left < right then .lt else if right < left then .gt else compareUnits rest tail

def Relation.ordered (relation : Relation) (ordering : Ordering) : Bool :=
  match relation, ordering with
  | .equal, .eq | .notEqual, .lt | .notEqual, .gt
  | .less, .lt | .lessEqual, .lt | .lessEqual, .eq
  | .greater, .gt | .greaterEqual, .gt | .greaterEqual, .eq => true
  | _, _ => false

def Relation.compareValues (relation : Relation) : Value → Value → Eval Value
  | .int left, .int right => .ok (.bool (relation.eval left right))
  | .immutableSequence .text left, .immutableSequence .text right
  | .immutableSequence .bytes left, .immutableSequence .bytes right =>
      .ok (.bool (relation.ordered (compareUnits left right)))
  | _, _ => .error .invalidValue

-- A successful evaluation returns normally without a modeled external effect.
-- Reaching a console operation deliberately stops the pure-normal evaluation.
def Term.eval (input : Inputs) (locals : Nat → Eval Value) : Term → Eval Value
  | .integer value => .ok (.int value)
  | .boolean value => .ok (.bool value)
  | .unit => .ok .unit
  | .parameter index => .ok (.int (input.integer index))
  | .sequenceParameter kind index => .ok (.immutableSequence kind (input.units index))
  | .sequenceLiteral kind units => .ok (.immutableSequence kind units)
  | .tupleParameter kind index =>
      .ok (.variadic kind (input.tupleLength index) (input.tupleInteger index) (input.tupleUnits index))
  | .concatenate left right =>
      (left.eval input locals).bind fun lhs =>
        (right.eval input locals).bind (Value.concatenate lhs)
  | .negate operand => ((operand.eval input locals).bind Value.asInt).bind fun value =>
      .ok (.int (-value))
  | .arithmetic operator left right =>
      ((left.eval input locals).bind Value.asInt).bind fun lhs =>
        ((right.eval input locals).bind Value.asInt).bind fun rhs =>
          operator.eval lhs rhs
  | .compare relation left right =>
      (left.eval input locals).bind fun lhs =>
        (right.eval input locals).bind (relation.compareValues lhs)
  | .branch condition yes no =>
      ((condition.eval input locals).bind Value.asBool).bind fun truth =>
        if truth then yes.eval input locals else no.eval input locals
  | .emptyTuple => .ok (.tuple [])
  | .tupleCons head tail =>
      (head.eval input locals).bind fun value =>
        ((tail.eval input locals).bind Value.asTuple).bind fun rest =>
          .ok (.tuple (value :: rest))
  | .subscript tuple index =>
      (tuple.eval input locals).bind fun values =>
        ((index.eval input locals).bind Value.asInt).bind fun offset =>
          Value.subscript values offset
  | .tupleElement tuple position =>
      ((tuple.eval input locals).bind Value.asTuple).bind fun values =>
        Value.atPosition values position
  | .length value => (value.eval input locals).bind Value.length
  | .slot index => locals index
  | .bind index argument body =>
      (argument.eval input locals).bind fun value =>
        body.eval input (extend locals index value)
  | .sequence first next => (first.eval input locals).bind fun _ => next.eval input locals
  | .handle exception body handler => Eval.handle exception (handler.eval input locals) (body.eval input locals)
  | .console => .error .console
  | .assertionFailure => .error .assertion
  | .loopLimit => .error .loopLimit
  | .fallthrough => .error .fallthrough

def Total (program : Term) : Prop :=
  ∀ input : Inputs, (program.eval input (fun _ => .error .invalidValue)).completed = true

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

private def binaryTerm (operator : Arithmetic) (left right : Kind × Term) :
    Except String (Kind × Term) := do
  if let .sequence kind := left.1 then
    let .add := operator | throw "Expected sequence concatenation"
    return (.sequence kind, .concatenate left.2 (← expect (.sequence kind) right))
  return (.int, .arithmetic operator (← expect .int left) (← expect .int right))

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

private def storedName (json : Json) : Except String String := do
  unless (← kindOf json) == "name" && (← json.getObjValAs? String "context") == "store" do
    throw "Expected a local name assignment"
  json.getObjValAs? String "identifier"

private def hexDigit (digit : Char) : Except String Nat :=
  if '0' ≤ digit && digit ≤ '9' then pure (digit.toNat - '0'.toNat)
  else if 'a' ≤ digit && digit ≤ 'f' then pure (digit.toNat - 'a'.toNat + 10)
  else throw "Invalid hex digit in bytes literal"

private def octets : List Char → Except String (List Nat)
  | [] => pure []
  | high :: low :: rest => do
      let value := (← hexDigit high) * 16 + (← hexDigit low)
      return value :: (← octets rest)
  | [_] => throw "Incomplete byte in bytes literal"

private def annotation (fuel : Nat) (json : Json) : Except String Kind := do
  let fuel + 1 := fuel | throw "AST annotation is too deep"
  match ← kindOf json with
  | "name" =>
    match ← loadedName json with
    | "int" => pure .int
    | "bool" => pure .bool
    | "str" => pure (.sequence .text)
    | "bytes" => pure (.sequence .bytes)
    | _ => throw "Unsupported type annotation"
  | "constant" =>
    unless (← kindOf (← json.getObjVal? "value")) == "none" do
      throw "Unsupported literal type annotation"
    return .unit
  | "subscript" =>
    unless (← loadedName (← json.getObjVal? "value")) == "tuple"
        && (← json.getObjValAs? String "context") == "load" do
      throw "Expected a fixed tuple type"
    let slice ← json.getObjVal? "slice"
    let elements ←
      if (← kindOf slice) == "tuple" then slice.getObjValAs? (List Json) "elements"
      else pure [slice]
    if let [element, marker] := elements then
      if ((marker.getObjVal? "value").bind kindOf).toOption == some "ellipsis" then
        let kind ← annotation fuel element
        match kind with
        | .int | .bool | .unit | .sequence _ => return .variadic kind
        | _ => throw "Unsupported variadic tuple element type"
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
  | .unit => pure .unit
  | .sequence kind => do
    let index ← get
    modify (· + 1)
    return .sequenceParameter kind index
  | .variadic kind => do
    let index ← get
    modify (· + 1)
    return .tupleParameter kind index
  | .tuple members => do
    let terms ← members.mapM symbolicValue
    return terms.foldr Term.tupleCons .emptyTuple

private def moduleItems (source : String) : Except String (List Json) := do
  let ast ← Json.parse source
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
  root.getObjValAs? (List Json) "items"

private inductive Binding where
  | function (definition : Json)
  | importedName (moduleName name : String)
  | importedModule (moduleName : String)
  | builtinLen
  | other

-- Direct calls require an unambiguous global binding and a module layout
-- with no executable rebinding. Efct also checks runtime dependency identity.
private def globalBinding (items : List Json) (sources : Json) (name : String) :
    Except String (Option Binding) := do
  let mut bindings := []
  for item in items do
    match ← kindOf item with
    | "function" =>
      if (← item.getObjValAs? String "name") == name then
        bindings := Binding.function item :: bindings
    | "import" | "import_from" =>
      let fromImport := (← kindOf item) == "import_from"
      if fromImport then
        unless (← item.getObjValAs? Nat "level") == 0 do
          throw "Relative imports are unsupported"
      for imported in ← item.getObjValAs? (List Json) "names" do
        let importedName ← imported.getObjValAs? String "name"
        let alias ← imported.getObjValAs? (Option String) "alias"
        let moduleName ← if fromImport then item.getObjValAs? String "module" else pure importedName
        unless ["efct", "__future__", "typing"].contains moduleName
            || (sources.getObjVal? moduleName).isOk do
          throw "Unsupported import in callable AST module"
        if importedName == "*" then
          throw "Star imports are unsupported"
        let defaultBinding := if fromImport then importedName else
          (importedName.splitOn ".").headD importedName
        if alias.getD defaultBinding == name then
          let binding := if fromImport then Binding.importedName moduleName importedName
            else if alias.isSome || defaultBinding == moduleName then Binding.importedModule moduleName
            else Binding.other
          bindings := binding :: bindings
    | "statement" =>
      let statement ← item.getObjVal? "statement"
      match ← kindOf statement with
      | "expression" =>
        let value ← statement.getObjVal? "value"
        unless (← kindOf value) == "constant" && (← kindOf (← value.getObjVal? "value")) == "str" do
          throw "Unsupported module expression"
      | "assign" =>
        let #[target] ← statement.getObjValAs? (Array Json) "targets"
          | throw "Unsupported module assignment"
        -- The Efct frontend validates this reserved module contract.
        unless (← storedName target) == "_efct" do
          throw "Unsupported module assignment"
        if name == "_efct" then
          bindings := Binding.other :: bindings
      | "pass" => pure ()
      | _ => throw "Unsupported module statement in callable AST module"
    | "type_ignore" => pure ()
    | _ => throw "Unsupported module item in callable AST module"
  match bindings with
  | [] => pure none
  | [binding] => pure (some binding)
  | _ => throw "Ambiguous global binding"

private structure Context where
  moduleName : String
  items : List Json
  projectSources : Json
  symbols : Symbols
  localNames : List String
  nextSlot : Nat
  activeFunctions : List (String × String)
  builtinLen : Bool

private def Context.bindLocal (context : Context) (name : String) (kind : Kind) : Context :=
  { context with
    symbols := (name, (kind, .slot context.nextSlot)) :: context.symbols
    nextSlot := context.nextSlot + 1
  }

private abbrev Continuation := Context → Nat → Except String Term

private structure Flow where
  next : Continuation
  onBreak : Option Continuation := none
  onContinue : Option Continuation := none

private def functionExit (kind : Kind) : Flow :=
  { next := fun _ _ => pure (if kind == .unit then .unit else .fallthrough) }

private def resolveTarget (context : Context) (callee : Json) :
    Except String (Option String × String × Binding) := do
  let lookup := fun name => do
    if context.localNames.contains name then
      throw "Calls through local values are unsupported"
    globalBinding context.items context.projectSources name
  let (moduleName, name, binding) ←
    match ← kindOf callee with
    | "name" =>
      let name ← loadedName callee
      match ← lookup name with
      | some (.importedName moduleName name) => pure (some moduleName, name, Binding.other)
      | some binding => pure (none, name, binding)
      | none =>
        if name == "len" && context.builtinLen then pure (none, name, Binding.builtinLen)
        else throw "Unknown global call target"
    | "attribute" =>
      unless (← callee.getObjValAs? String "context") == "load" do
        throw "Expected an attribute read"
      let root ← loadedName (← callee.getObjVal? "value")
      let some (.importedModule moduleName) ← lookup root | throw "Expected a direct module import"
      pure (some moduleName, ← callee.getObjValAs? String "name", Binding.other)
    | _ => throw "Unsupported call target"
  return (moduleName, name, binding)

private def assignmentName (statement : Json) : Except String String := do
  let target ← if (← kindOf statement) == "assign" then do
    let #[target] ← statement.getObjValAs? (Array Json) "targets"
      | throw "Expected one local assignment target"
    pure target
  else statement.getObjVal? "target"
  storedName target

private def handlerException (context : Context) (handler : Json) : Except String ExceptionKind := do
  unless (← kindOf handler) == "typed" do
    throw "Expected an exception handler without a binding"
  let name ← loadedName (← handler.getObjVal? "exception")
  if context.localNames.contains name then
    throw "Exception type is shadowed by a local binding"
  unless (← globalBinding context.items context.projectSources name).isNone do
    throw "Exception type is shadowed by a global binding"
  match name with
  | "ZeroDivisionError" => pure .zeroDivision
  | "IndexError" => pure .index
  | _ => throw "Unsupported exception selector"

-- Python decides which names are local for the entire function, even when
-- the statement binding the name is unreachable.
private def localNames (fuel : Nat) (statements : List Json) : Except String (List String) := do
  let fuel + 1 := fuel | throw "AST scope is too deep"
  let names ← statements.mapM fun statement => do
    match ← kindOf statement with
    | "assign" | "annotated_assignment" | "augmented_assignment" => return [← assignmentName statement]
    | "if" | "for" | "while" =>
      let loopTargets ← if (← kindOf statement) == "for" then
        pure [← storedName (← statement.getObjVal? "target")]
      else pure []
      return loopTargets ++ (← localNames fuel (← statement.getObjValAs? (List Json) "body")) ++
        (← localNames fuel (← statement.getObjValAs? (List Json) "otherwise"))
    | "try" =>
      let [body] ← statement.getObjValAs? (List Json) "body" | throw "Expected one try statement"
      unless (← kindOf body) == "return" do
        throw "Expected return inside try"
      let [handler] ← statement.getObjValAs? (List Json) "handlers" | throw "Expected one handler"
      unless (← kindOf handler) == "typed"
          && (← statement.getObjValAs? (List Json) "otherwise").isEmpty
          && (← statement.getObjValAs? (List Json) "finalizer").isEmpty do
        throw "Unsupported exception handling scope"
      localNames fuel (← handler.getObjValAs? (List Json) "body")
    | "return" | "expression" | "assert" | "pass" | "break" | "continue" => return []
    | _ => throw "Unsupported binding scope"
  return names.flatten

private def compareChain (left : Term) (slot : Nat) : List (Relation × Term) → Term
  | [] => .boolean true
  | [(relation, right)] => .compare relation left right
  | (relation, right) :: rest => .bind slot right
      (.branch (.compare relation left (.slot slot)) (compareChain (.slot slot) (slot + 1) rest)
        (.boolean false))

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
    | "none" => return (.unit, .unit)
    | "str" =>
      let literal ← literal.getObjValAs? String "value"
      unless literal.utf8ByteSize <= 1024 do throw "String literal is too large"
      return (.sequence .text, .sequenceLiteral .text (literal.toList.map Char.toNat))
    | "bytes" =>
      let literal ← literal.getObjValAs? String "value"
      unless literal.utf8ByteSize <= 2048 do throw "Bytes literal is too large"
      return (.sequence .bytes, .sequenceLiteral .bytes (← octets literal.toList))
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
    let (kind, tuple) ← child "value"
    let index ← expect .int (← child "slice")
    match kind with
    | .tuple members => return (← memberKind members index, .subscript tuple index)
    | .variadic element => return (element, .subscript tuple index)
    | _ => throw "Expected a tuple"
  | "unary" =>
    let operand ← child "operand"
    match ← json.getObjValAs? String "operator" with
    | "positive" => return (.int, ← expect .int operand)
    | "negative" => return (.int, .negate (← expect .int operand))
    | "not" => return (.bool, .branch (← expect .bool operand) (.boolean false) (.boolean true))
    | _ => throw "Unsupported unary operator"
  | "binary" =>
    let operator ← decodeArithmetic (← json.getObjValAs? String "operator")
    binaryTerm operator (← child "left") (← child "right")
  | "compare" =>
    let operators ← json.getObjValAs? (List String) "operators"
    let operands ← json.getObjValAs? (List Json) "comparators"
    unless operators.length == operands.length && !operators.isEmpty && operators.length <= 16 do
      throw "Unsupported comparison chain"
    let (kind, left) ← child "left"
    match kind with
    | .int | .sequence _ => pure ()
    | _ => throw "Unsupported comparison operand type"
    let rest ← (operators.zip operands).mapM fun (operator, right) => do
      return (← decodeRelation operator, ← expect kind (← decodeTerm context fuel right))
    let slot := context.nextSlot
    return (.bool, .bind slot left (compareChain (.slot slot) (slot + 1) rest))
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
    let (importModule, name, binding) ← resolveTarget context (← json.getObjVal? "callee")
    unless (← json.getObjValAs? (Array Json) "keywords").isEmpty do
      throw "Keyword arguments are unsupported"
    let args ← json.getObjValAs? (List Json) "arguments"
    unless args.length <= 16 do
      throw "Too many call arguments"
    let values ← args.mapM (decodeTerm context fuel)
    if let .builtinLen := binding then
      let [(kind, value)] := values | throw "Expected one argument to len"
      match kind with
      | .tuple _ | .variadic _ | .sequence _ => return (.int, .length value)
      | _ => throw "Expected a tuple, string, or bytes argument to len"
    let moduleName := importModule.getD context.moduleName
    let (items, definition) ← match importModule with
      | none => pure (context.items, some binding)
      | some moduleName => do
        let items ← moduleItems (← context.projectSources.getObjValAs? String moduleName)
        pure (items, ← globalBinding items context.projectSources name)
    let some (.function function) := definition | throw "Expected a unique project function"
    let key := (moduleName, name)
    if context.activeFunctions.contains key || context.activeFunctions.length >= 5 then
      throw "Recursive or deeply nested call"
    let formals ← parameters function
    unless values.length == formals.length do
      throw "Expected every argument explicitly"
    let arguments ← (values.zip formals).mapM fun (value, (_, kind)) => expect kind value
    let firstSlot := context.activeFunctions.length * 64
    let symbols := formals.zipIdx.map fun ((parameter, kind), index) =>
      (parameter, (kind, Term.slot (firstSlot + index)))
    let body ← function.getObjValAs? (List Json) "body"
    let names ← localNames 32 body
    let callee := { context with
      moduleName := moduleName
      items := items
      symbols := symbols
      localNames := formals.map Prod.fst ++ names
      nextSlot := firstSlot + 16
      activeFunctions := key :: context.activeFunctions
    }
    let kind ← annotation 8 (← function.getObjVal? "returns")
    let body ← decodeBlock callee kind fuel body (functionExit kind)
    let program := arguments.zipIdx.foldr (fun (arg, index) body =>
      Term.bind (firstSlot + index) arg body) body
    return (kind, program)
  | _ => throw "Unsupported AST expression"

private partial def decodeBlock (context : Context) (kind : Kind) (fuel : Nat)
    (statements : List Json) (flow : Flow) : Except String Term := do
  let statement :: rest := statements | return ← flow.next context fuel
  let fuel + 1 := fuel | throw "AST block is too deep"
  let next := fun context fuel => decodeBlock context kind fuel rest flow
  let statementKind ← kindOf statement
  match statementKind with
  | "return" =>
    let value ← statement.getObjVal? "value"
    if value == .null then expect kind (.unit, .unit)
    else expect kind (← decodeTerm context 32 value)
  | "if" =>
    let decodeArm := fun field => do
      let arm ← statement.getObjValAs? (List Json) field
      decodeBlock context kind fuel (arm ++ rest) flow
    let condition ← expect .bool (← decodeTerm context 32 (← statement.getObjVal? "condition"))
    return .branch condition (← decodeArm "body") (← decodeArm "otherwise")
  | "assign" | "annotated_assignment" | "augmented_assignment" =>
    let name ← assignmentName statement
    let value ← statement.getObjVal? "value"
    if statementKind == "annotated_assignment" && value == .null then
      -- A declaration without a value leaves the existing local unchanged.
      return ← next context fuel
    let (valueKind, term) ← decodeTerm context 32 value
    let (valueKind, term) ← match statementKind with
      | "annotated_assignment" => do
        let declared ← annotation 8 (← statement.getObjVal? "annotation")
        pure (declared, ← expect declared (valueKind, term))
      | "augmented_assignment" => do
        let some left := context.symbols.lookup name | throw "Unbound augmented assignment target"
        let operator ← decodeArithmetic (← statement.getObjValAs? String "operator")
        binaryTerm operator left (valueKind, term)
      | _ => pure (valueKind, term)
    let body ← next (context.bindLocal name valueKind) fuel
    return .bind context.nextSlot term body
  | "assert" =>
    let condition ← expect .bool (← decodeTerm context 32 (← statement.getObjVal? "condition"))
    return .branch condition (← next context fuel) .assertionFailure
  | "for" | "while" =>
    let body ← statement.getObjValAs? (List Json) "body"
    let otherwise ← statement.getObjValAs? (List Json) "otherwise"
    let exhausted := fun context fuel => decodeBlock context kind fuel (otherwise ++ rest) flow
    if statementKind == "for" then
      let (.tuple members, value) ← decodeTerm context 32 (← statement.getObjVal? "iterable")
        | throw "Expected a fixed tuple iterable"
      let target ← storedName (← statement.getObjVal? "target")
      let iterator := context.nextSlot
      let loopContext := { context with nextSlot := iterator + 1 }
      let program ← decodeFor loopContext kind fuel body iterator target members.zipIdx next exhausted
      return .bind iterator value program
    let condition ← statement.getObjVal? "condition"
    decodeWhile context kind fuel body condition 3 next exhausted
  | "break" =>
    let some resume := flow.onBreak | throw "Expected an enclosing loop"
    resume context fuel
  | "continue" =>
    let some resume := flow.onContinue | throw "Expected an enclosing loop"
    resume context fuel
  | "try" =>
    let [returned] ← statement.getObjValAs? (List Json) "body" | throw "Expected one try statement"
    let [handler] ← statement.getObjValAs? (List Json) "handlers" | throw "Expected one handler"
    let exception ← handlerException context handler
    let body ← decodeBlock context kind fuel [returned] flow
    let recovery ← decodeBlock context kind fuel ((← handler.getObjValAs? (List Json) "body") ++ rest) flow
    return .handle exception body recovery
  | "expression" =>
    let value ← statement.getObjVal? "value"
    let isPrint := (kindOf value).toOption == some "call"
      && ((value.getObjVal? "callee").bind loadedName).toOption == some "print"
    if isPrint then
      -- Even evaluation of a print argument is outside this branch's proof
      -- if the program cannot reach the statement at all.
      return .console
    let (_, first) ← decodeTerm context 32 value
    return .sequence first (← next context fuel)
  | "pass" => next context fuel
  | _ => throw "Unsupported AST statement"

private partial def decodeFor (context : Context) (kind : Kind) (fuel : Nat)
    (body : List Json) (iterator : Nat) (target : String) (remaining : List (Kind × Nat))
    (onBreak exhausted : Continuation) : Except String Term := do
  let (element, offset) :: remaining := remaining | return ← exhausted context fuel
  let fuel + 1 := fuel | throw "AST loop is too large"
  let advance := fun context fuel =>
    decodeFor context kind fuel body iterator target remaining onBreak exhausted
  let program ← decodeBlock (context.bindLocal target element) kind fuel body
      { next := advance, onBreak := some onBreak, onContinue := some advance }
  let value := Term.tupleElement (.slot iterator) offset
  return .bind context.nextSlot value program

-- When the bound is exhausted, evaluate the test once more. A proof can
-- succeed only if every input has already exited or fails that final test.
private partial def decodeWhile (context : Context) (kind : Kind) (fuel : Nat)
    (body : List Json) (test : Json) (remaining : Nat)
    (onBreak exhausted : Continuation) : Except String Term := do
  let fuel + 1 := fuel | throw "AST loop is too large"
  let condition ← expect .bool (← decodeTerm context 32 test)
  let finished ← exhausted context fuel
  let count + 1 := remaining | return .branch condition .loopLimit finished
  let advance := fun context fuel => decodeWhile context kind fuel body test count onBreak exhausted
  let iteration ← decodeBlock context kind fuel body
      { next := advance, onBreak := some onBreak, onContinue := some advance }
  return .branch condition iteration finished
end

private def decodeProgram (payload : String) : Except String Term := do
  let request ← Json.parse payload
  unless (← request.getObjValAs? Nat "version") == 6 do
    throw "Unknown AST proof protocol"
  let span ← request.getObjVal? "function_span"
  let moduleName ← request.getObjValAs? String "module"
  let projectSources ← request.getObjVal? "project_sources"
  let ast ← match ← request.getObjValAs? (Option String) "ast" with
    | some ast => pure ast
    | none => projectSources.getObjValAs? String moduleName
  let items ← moduleItems ast
  let functions := items.filter fun item =>
    (kindOf item).toOption == some "function" && (item.getObjVal? "span").toOption == some span
  let [function] := functions | throw "Expected a unique source function"
  let formals ← parameters function
  let name ← function.getObjValAs? String "name"
  let build : StateM Nat Symbols := formals.mapM fun (parameter, kind) => do
    return (parameter, (kind, ← symbolicValue kind))
  let (symbols, _) := build.run 0
  let builtinLen ← request.getObjValAs? Bool "builtin_len"
  let body ← function.getObjValAs? (List Json) "body"
  let names ← localNames 32 body
  let context : Context := {
    moduleName := moduleName
    items := items
    projectSources := projectSources
    symbols := symbols
    localNames := formals.map Prod.fst ++ names
    nextSlot := 16
    activeFunctions := [(moduleName, name)]
    builtinLen := builtinLen
  }
  let kind ← annotation 8 (← function.getObjVal? "returns")
  decodeBlock context kind 32 body (functionExit kind)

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
