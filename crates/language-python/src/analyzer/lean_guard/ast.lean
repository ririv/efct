namespace EfctAst
open Lean Meta Elab

inductive SequenceKind where
  | text | bytes
  deriving BEq, ToExpr

inductive Kind where
  | int | bool | unit | sequence (kind : SequenceKind) | tuple (members : List Kind)
  | variadic (element : Kind)
  | exception
  | range
  deriving BEq, ToExpr

inductive Arithmetic where
  | add | subtract | multiply | floorDivide | modulo
  deriving ToExpr

inductive Relation where
  | equal | notEqual | less | lessEqual | greater | greaterEqual
  deriving ToExpr

inductive ExceptionKind where
  | base | arithmetic | zeroDivision | lookup | index | key | assertion
  | os | runtime | notImplemented | value | typeError
  deriving ToExpr

def ExceptionKind.matches : ExceptionKind → ExceptionKind → Bool
  | _, .base
  | .arithmetic, .arithmetic | .zeroDivision, .arithmetic | .zeroDivision, .zeroDivision
  | .lookup, .lookup | .index, .lookup | .key, .lookup | .index, .index | .key, .key
  | .assertion, .assertion | .os, .os | .runtime, .runtime | .notImplemented, .runtime
  | .notImplemented, .notImplemented | .value, .value | .typeError, .typeError => true
  | _, _ => false

inductive Failure where
  | raised (exception : ExceptionKind)
  | console | loopLimit | fallthrough | invalidValue

abbrev Eval := Except Failure

structure Inputs where
  integer : Nat → Int
  units : Nat → List Nat
  tupleLength : Nat → Nat
  tupleInteger : Nat → Nat → Int
  tupleUnits : Nat → Nat → List Nat
  assertionsEnabled : Bool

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
  | range (start stop step : Term)
  | forEach (iterator : Term) (slot : Nat) (body : Term)
  | slot (index : Nat)
  | bind (index : Nat) (argument body : Term)
  | sequence (first next : Term)
  | attempt (index : Nat) (action success handler : Term)
  | exception (kind : ExceptionKind)
  | raiseException (value : Term)
  | handleException (index : Nat) (selectors : List ExceptionKind) (yes no : Term)
  | console
  | assertionsEnabled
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
  | range (start step : Int) (length : Nat)
  | exception (kind : ExceptionKind)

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

def makeRange (start stop step : Int) : Eval Value :=
  if step = 0 then .error (.raised .value)
  else if step = 1 then .ok (.range start step (stop - start).toNat)
  else
    let distance := if step < 0 then start - stop else stop - start
    let stride := if step < 0 then -step else step
    .ok (.range start step ((distance + stride - 1) / stride).toNat)

def Value.iterationCount : Value → Eval Nat
  | .range _ _ count | .variadic _ count _ _ => .ok count
  | _ => .error .invalidValue

def Value.iterationElement : Value → Nat → Eval Value
  | .range start step _, position => .ok (.int (start + Int.ofNat position * step))
  | .variadic kind _ integer units, position => tupleElement kind (integer position) (units position)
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

def Eval.attempt (success : α → Eval β) (handler : ExceptionKind → Eval β) : Eval α → Eval β
  | .ok value => success value
  | .error (.raised exception) => handler exception
  | .error failure => .error failure

theorem bindOk (value : α) (next : α → Eval β) : (Except.ok value).bind next = next value := rfl

theorem bindError (failure : Failure) (next : α → Eval β) :
    (Except.error failure).bind next = .error failure := rfl

theorem attemptOk (success : α → Eval β) (handler : ExceptionKind → Eval β) (value : α) :
    Eval.attempt success handler (.ok value) = success value := rfl

theorem attemptRaised (success : α → Eval β) (handler : ExceptionKind → Eval β)
    (exception : ExceptionKind) :
    Eval.attempt success handler (.error (.raised exception)) = handler exception := rfl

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

theorem attemptIf (condition : Prop) [Decidable condition] (yes no : Eval α)
    (success : α → Eval β) (handler : ExceptionKind → Eval β) :
    Eval.attempt success handler (if condition then yes else no) =
      (if condition then Eval.attempt success handler yes else Eval.attempt success handler no) := by
  by_cases holds : condition <;> simp [holds]

def Eval.iterate (step : Nat → Eval Value) : Nat → Eval Value
  | 0 => .ok .unit
  | n + 1 => (iterate step n).bind fun _ => (step n).bind fun _ => .ok .unit

theorem iterateOk (step : Nat → Eval Value) (count : Nat)
    (every : ∀ index, index < count → (step index).completed = true) :
    Eval.iterate step count = .ok .unit := by
  induction count with
  | zero => rfl
  | succ count previous =>
    have prefixOk := previous (fun index bound => every index (Nat.lt_trans bound (Nat.lt_succ_self count)))
    have lastOk := every count (Nat.lt_succ_self count)
    simp only [Eval.iterate, prefixOk, bindOk]
    cases stepResult : step count with
    | ok value => rfl
    | error failure => simp [stepResult, Eval.completed] at lastOk

theorem completedIterationBind (step : Nat → Eval Value) (count : Nat) (next : Value → Eval α)
    (every : ∀ index, index < count → (step index).completed = true)
    (done : (next .unit).completed = true) :
    Eval.completed ((Eval.iterate step count).bind next) = true := by
  rw [iterateOk step count every, bindOk]
  exact done

theorem completedIterationAttempt (step : Nat → Eval Value) (count : Nat)
    (next : Value → Eval α) (handler : ExceptionKind → Eval α)
    (every : ∀ index, index < count → (step index).completed = true)
    (done : (next .unit).completed = true) :
    (Eval.attempt next handler (Eval.iterate step count)).completed = true := by
  rw [iterateOk step count every, attemptOk]
  exact done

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
  | .range start stop step =>
      ((start.eval input locals).bind Value.asInt).bind fun first =>
        ((stop.eval input locals).bind Value.asInt).bind fun limit =>
          ((step.eval input locals).bind Value.asInt).bind fun increment =>
            makeRange first limit increment
  | .forEach iterator elementSlot body =>
      (iterator.eval input locals).bind fun iterable =>
        iterable.iterationCount.bind fun count =>
          Eval.iterate (fun index => (iterable.iterationElement index).bind fun item =>
            body.eval input (extend locals elementSlot item)) count
  | .slot index => locals index
  | .bind index argument body =>
      (argument.eval input locals).bind fun value =>
        body.eval input (extend locals index value)
  | .sequence first next => (first.eval input locals).bind fun _ => next.eval input locals
  | .attempt index action success handler =>
      Eval.attempt (fun value => success.eval input (extend locals index value))
        (fun kind => handler.eval input (extend locals index (.exception kind)))
        (action.eval input locals)
  | .exception kind => .ok (.exception kind)
  | .raiseException term =>
      (term.eval input locals).bind fun
        | .exception kind => .error (.raised kind)
        | _ => .error .invalidValue
  | .handleException index selectors yes no =>
      match locals index with
      | .ok (.exception kind) =>
          if selectors.any kind.matches then yes.eval input locals else no.eval input locals
      | _ => .error .invalidValue
  | .console => .error .console
  | .assertionsEnabled => .ok (.bool input.assertionsEnabled)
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
  | .exception | .range => pure .fallthrough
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
  | builtinRange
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
  builtinRange : Bool
  builtinExceptions : Bool
  currentException : Option Nat := none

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
  onReturn : Option (Context → Nat → Term → Except String Term) := none
  onRaise : Option (Context → Nat → Nat → Except String Term) := none

private def Flow.returnValue (flow : Flow) (context : Context) (fuel : Nat) (value : Term) :
    Except String Term :=
  match flow.onReturn with
  | some resume => resume context fuel value
  | none => pure value

private def Flow.propagate (flow : Flow) (context : Context) (fuel slot : Nat) : Except String Term :=
  match flow.onRaise with
  | some resume => resume context fuel slot
  | none => pure (.raiseException (.slot slot))

private def Flow.bindAction (flow : Flow) (context : Context) (fuel : Nat)
    (action success : Term) : Except String Term := do
  let slot := context.nextSlot
  let some resume := flow.onRaise | return .bind slot action success
  match action with
  | .integer _ | .boolean _ | .unit | .parameter _ | .sequenceParameter _ _
  | .sequenceLiteral _ _ | .tupleParameter _ _ | .slot _ | .exception _ =>
    return .bind slot action success
  | _ =>
    let recovery ← resume { context with nextSlot := slot + 1 } fuel slot
    return .attempt slot action success recovery

-- Leaving a handler deletes its bound name. Leaving a handler or an
-- exceptional finalizer restores the enclosing active exception.
private def Flow.afterContext (flow : Flow) (leave : Context → Context) : Flow :=
  { next := fun context fuel => flow.next (leave context) fuel
    onBreak := flow.onBreak.map fun resume context fuel => resume (leave context) fuel
    onContinue := flow.onContinue.map fun resume context fuel => resume (leave context) fuel
    onReturn := flow.onReturn.map fun resume context fuel value => resume (leave context) fuel value
    onRaise := flow.onRaise.map fun resume context fuel slot => resume (leave context) fuel slot }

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
        else if name == "range" && context.builtinRange then pure (none, name, Binding.builtinRange)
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

private def exceptionClass (context : Context) (expression : Json) : Except String ExceptionKind := do
  unless context.builtinExceptions do
    throw "A registered external symbol can override a builtin exception"
  let name ← loadedName expression
  if context.localNames.contains name then
    throw "Exception type is shadowed by a local binding"
  unless (← globalBinding context.items context.projectSources name).isNone do
    throw "Exception type is shadowed by a global binding"
  match name with
  | "Exception" => pure .base
  | "ArithmeticError" => pure .arithmetic
  | "ZeroDivisionError" => pure .zeroDivision
  | "LookupError" => pure .lookup
  | "IndexError" => pure .index
  | "KeyError" => pure .key
  | "AssertionError" => pure .assertion
  | "OSError" => pure .os
  | "RuntimeError" => pure .runtime
  | "NotImplementedError" => pure .notImplemented
  | "ValueError" => pure .value
  | "TypeError" => pure .typeError
  | _ => throw "Unsupported exception selector"

private def exceptionSelectors (context : Context) (handler : Json) :
    Except String (List ExceptionKind) := do
  if (← kindOf handler) == "bare" then
    return [.base]
  let selector ← handler.getObjVal? "exception"
  if (← kindOf selector) == "tuple" then
    let elements ← selector.getObjValAs? (List Json) "elements"
    elements.mapM (exceptionClass context)
  else
    return [← exceptionClass context selector]

private def raisedValue (context : Context) (expression : Json) : Except String Term := do
  if expression == .null then
    let some slot := context.currentException | throw "No modeled active exception"
    return .slot slot
  match ← kindOf expression with
  | "name" =>
    let name ← loadedName expression
    if let some (.exception, value) := context.symbols.lookup name then
      return value
    return .exception (← exceptionClass context expression)
  | "call" =>
    unless (← expression.getObjValAs? (List Json) "keywords").isEmpty do
      throw "Exception keywords are unsupported"
    match ← expression.getObjValAs? (List Json) "arguments" with
    | [] => pure ()
    | [message] =>
      unless (← kindOf message) == "constant"
          && (← kindOf (← message.getObjVal? "value")) == "str" do
        throw "Expected a literal exception message"
    | _ => throw "Unsupported exception arguments"
    return .exception (← exceptionClass context (← expression.getObjVal? "callee"))
  | _ => throw "Unsupported raised expression"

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
      let handlers ← statement.getObjValAs? (List Json) "handlers"
      let handlerNames ← handlers.mapM fun handler => do
        let names ← localNames fuel (← handler.getObjValAs? (List Json) "body")
        if (← kindOf handler) == "typed_binding" then
          return (← handler.getObjValAs? String "binding") :: names
        return names
      return (← localNames fuel (← statement.getObjValAs? (List Json) "body")) ++
        handlerNames.flatten ++ (← localNames fuel (← statement.getObjValAs? (List Json) "otherwise")) ++
        (← localNames fuel (← statement.getObjValAs? (List Json) "finalizer"))
    | "return" | "expression" | "assert" | "pass" | "break" | "continue" | "raise" => return []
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
    if let .builtinRange := binding then
      let integers ← values.mapM (expect .int)
      let program ← match integers with
        | [stop] => pure (Term.range (.integer 0) stop (.integer 1))
        | [start, stop] => pure (Term.range start stop (.integer 1))
        | [start, stop, step] => pure (Term.range start stop step)
        | _ => throw "Expected one to three range arguments"
      return (.range, program)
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
    let firstSlot := context.nextSlot + 16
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
      currentException := none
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
    let value ← if value == .null then expect kind (.unit, .unit)
      else expect kind (← decodeTerm context 32 value)
    if flow.onRaise.isNone && flow.onReturn.isNone then return value
    let slot := context.nextSlot
    let success ← flow.returnValue { context with nextSlot := slot + 1 } fuel (.slot slot)
    flow.bindAction context fuel value success
  | "if" =>
    let decodeArm := fun context field => do
      let arm ← statement.getObjValAs? (List Json) field
      decodeBlock context kind fuel (arm ++ rest) flow
    let condition ← expect .bool (← decodeTerm context 32 (← statement.getObjVal? "condition"))
    if flow.onRaise.isNone then
      return .branch condition (← decodeArm context "body") (← decodeArm context "otherwise")
    let slot := context.nextSlot
    let branchContext := { context with nextSlot := slot + 1 }
    let result := Term.branch (.slot slot) (← decodeArm branchContext "body") (← decodeArm branchContext "otherwise")
    flow.bindAction context fuel condition result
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
    flow.bindAction context fuel term body
  | "assert" =>
    let condition ← expect .bool (← decodeTerm context 32 (← statement.getObjVal? "condition"))
    let failure := Term.raiseException (.exception .assertion)
    let message ← statement.getObjVal? "message"
    let failure ← if message == .null then pure failure
      else do
        let (_, message) ← decodeTerm context 32 message
        pure (.sequence message failure)
    let disabled ← next context fuel
    let enabled ← if flow.onRaise.isNone then
      pure (Term.branch condition disabled failure)
    else do
      let slot := context.nextSlot
      let success ← next { context with nextSlot := slot + 1 } fuel
      let failure ← flow.bindAction context fuel failure .fallthrough
      flow.bindAction context fuel condition (.branch (.slot slot) success failure)
    -- Optimized CPython skips the condition and message entirely.
    return .branch .assertionsEnabled enabled disabled
  | "for" | "while" =>
    let body ← statement.getObjValAs? (List Json) "body"
    let otherwise ← statement.getObjValAs? (List Json) "otherwise"
    let exhausted := fun context fuel => decodeBlock context kind fuel (otherwise ++ rest) flow
    if statementKind == "for" then
      let (iterableKind, value) ← decodeTerm context 32 (← statement.getObjVal? "iterable")
      let target ← storedName (← statement.getObjVal? "target")
      let iterator := context.nextSlot
      let loopContext := { context with nextSlot := iterator + 1 }
      if let .tuple members := iterableKind then
        let program ← decodeFor loopContext kind fuel body iterator target members.zipIdx flow next exhausted
        return ← flow.bindAction context fuel value program
      let elementKind ← match iterableKind with
        | .variadic element => pure element
        | .range => pure Kind.int
        | _ => throw "Unsupported iterable value"
      unless (← localNames 32 body).isEmpty do
        throw "A variable-length loop may not assign locals in this proof fragment"
      let elementSlot := loopContext.nextSlot
      let endIteration : Continuation := fun _ _ => pure .unit
      let iteration ← decodeBlock (loopContext.bindLocal target elementKind) kind fuel body
        { next := endIteration
          onContinue := some endIteration
          onReturn := some fun _ _ _ => throw "Return from a variable-length loop is unsupported" }
      -- The statement can leave the target bound to its final or failing item.
      -- The continuation must not use the target until it is assigned again.
      let afterLoop := { loopContext with
        nextSlot := elementSlot + 1
        symbols := loopContext.symbols.filter fun (name, _) => name != target }
      let finished ← exhausted afterLoop fuel
      let iterations ← flow.bindAction afterLoop fuel (.forEach (.slot iterator) elementSlot iteration) finished
      return ← flow.bindAction context fuel value iterations
    let condition ← statement.getObjVal? "condition"
    decodeWhile context kind fuel body condition 3 flow next exhausted
  | "break" =>
    let some resume := flow.onBreak | throw "Expected an enclosing loop"
    resume context fuel
  | "continue" =>
    let some resume := flow.onContinue | throw "Expected an enclosing loop"
    resume context fuel
  | "try" =>
    let body ← statement.getObjValAs? (List Json) "body"
    let handlers ← statement.getObjValAs? (List Json) "handlers"
    let otherwise ← statement.getObjValAs? (List Json) "otherwise"
    let finalizer ← statement.getObjValAs? (List Json) "finalizer"
    let exit := if finalizer.isEmpty then { flow with next } else
      let finish := fun resume context fuel =>
        decodeBlock context kind fuel finalizer { flow with next := resume }
      { next := finish next
        onBreak := flow.onBreak.map finish
        onContinue := flow.onContinue.map finish
        onReturn := some fun context fuel value =>
          finish (fun state fuel => flow.returnValue state fuel value) context fuel
        onRaise := some fun context fuel slot =>
          let restore := fun state => { state with currentException := context.currentException }
          let exceptionalExit :=
            ({ flow with next := fun state fuel => flow.propagate state fuel slot }).afterContext restore
          decodeBlock { context with currentException := some slot } kind fuel finalizer exceptionalExit }
    let bodyFlow := {
      exit with
      next := fun state fuel => decodeBlock state kind fuel otherwise exit
      onRaise := if handlers.isEmpty then exit.onRaise else
        some fun state fuel slot => decodeHandlers state kind fuel handlers exit slot
    }
    decodeBlock context kind fuel body bodyFlow
  | "raise" =>
    unless (← statement.getObjVal? "cause") == .null do
      throw "Explicit exception causes are unsupported"
    let value ← raisedValue context (← statement.getObjVal? "exception")
    let action := Term.raiseException value
    if flow.onRaise.isNone then return action
    flow.bindAction context fuel action .fallthrough
  | "expression" =>
    let value ← statement.getObjVal? "value"
    let isPrint := (kindOf value).toOption == some "call"
      && ((value.getObjVal? "callee").bind loadedName).toOption == some "print"
    if isPrint then
      -- Even evaluation of a print argument is outside this branch's proof
      -- if the program cannot reach the statement at all.
      return .console
    let (_, first) ← decodeTerm context 32 value
    if flow.onRaise.isNone then return .sequence first (← next context fuel)
    flow.bindAction context fuel first (← next { context with nextSlot := context.nextSlot + 1 } fuel)
  | "pass" => next context fuel
  | _ => throw "Unsupported AST statement"

private partial def decodeFor (context : Context) (kind : Kind) (fuel : Nat)
    (body : List Json) (iterator : Nat) (target : String) (remaining : List (Kind × Nat))
    (flow : Flow) (onBreak exhausted : Continuation) : Except String Term := do
  let (element, offset) :: remaining := remaining | return ← exhausted context fuel
  let fuel + 1 := fuel | throw "AST loop is too large"
  let advance := fun context fuel =>
    decodeFor context kind fuel body iterator target remaining flow onBreak exhausted
  let program ← decodeBlock (context.bindLocal target element) kind fuel body
      { flow with next := advance, onBreak := some onBreak, onContinue := some advance }
  let value := Term.tupleElement (.slot iterator) offset
  return .bind context.nextSlot value program

-- When the bound is exhausted, evaluate the test once more. A proof can
-- succeed only if every input has already exited or fails that final test.
private partial def decodeWhile (context : Context) (kind : Kind) (fuel : Nat)
    (body : List Json) (testJson : Json) (remaining : Nat)
    (flow : Flow) (onBreak exhausted : Continuation) : Except String Term := do
  let fuel + 1 := fuel | throw "AST loop is too large"
  let condition ← expect .bool (← decodeTerm context 32 testJson)
  let build := fun branchContext test => do
    let finished ← exhausted branchContext fuel
    let count + 1 := remaining | return Term.branch test .loopLimit finished
    let advance := fun context fuel => decodeWhile context kind fuel body testJson count flow onBreak exhausted
    let iteration ← decodeBlock branchContext kind fuel body
        { flow with next := advance, onBreak := some onBreak, onContinue := some advance }
    return .branch test iteration finished
  if flow.onRaise.isNone then return ← build context condition
  let slot := context.nextSlot
  flow.bindAction context fuel condition (← build { context with nextSlot := slot + 1 } (.slot slot))

private partial def decodeHandlers (context : Context) (kind : Kind) (fuel : Nat)
    (handlers : List Json) (exit : Flow) (slot : Nat) : Except String Term := do
  let handler :: rest := handlers | return ← exit.propagate context fuel slot
  let fuel + 1 := fuel | throw "Too many exception handlers"
  let selectors ← exceptionSelectors context handler
  let binding ← if (← kindOf handler) == "typed_binding" then
    pure (some (← handler.getObjValAs? String "binding"))
    else pure none
  let handlerContext := { context with
    currentException := some slot
    symbols := match binding with
      | some name => (name, (.exception, .slot slot)) :: context.symbols
      | none => context.symbols }
  let leave := fun state => { state with
    currentException := context.currentException
    symbols := state.symbols.filter fun (name, _) => some name != binding }
  let recovery ← decodeBlock handlerContext kind fuel
    (← handler.getObjValAs? (List Json) "body") (exit.afterContext leave)
  if (← kindOf handler) == "bare" then return recovery
  return .handleException slot selectors recovery (← decodeHandlers context kind fuel rest exit slot)
end

private def decodeProgram (payload : String) : Except String Term := do
  let request ← Json.parse payload
  unless (← request.getObjValAs? Nat "version") == 7 do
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
  let builtinRange ← request.getObjValAs? Bool "builtin_range"
  let builtinExceptions ← request.getObjValAs? Bool "builtin_exceptions"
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
    builtinRange := builtinRange
    builtinExceptions := builtinExceptions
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
