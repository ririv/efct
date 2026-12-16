namespace EfctAst
open Lean Meta Elab

inductive SequenceKind where
  | text | bytes
  deriving BEq, ToExpr

inductive Kind where
  | never | int | bool | unit | sequence (kind : SequenceKind) | tuple (members : List Kind)
  | variadic (element : Kind)
  | optional (element : Kind)
  | localList (identity : Nat) (element : Kind)
  | record (moduleName name : String) (fields : List (String × Kind))
  | result (success failure : Kind)
  | map (key item : Kind)
  | frozenSet (element : Kind)
  | pureCallable (parameters : List Kind) (returns : Kind)
  | effectCallable (parameters : List Kind) (returns : Kind) (effectVariable : String)
  | resultVariant (success : Bool) (payload : Kind)
  | exception | opaque
  | range
  deriving BEq, ToExpr

inductive TextMethod where
  | strip | lower | repr
  deriving ToExpr

inductive Arithmetic where
  | add | subtract | multiply | floorDivide | modulo
  deriving ToExpr

inductive Relation where
  | equal | notEqual | less | lessEqual | greater | greaterEqual
  | sameNone | differentNone
  deriving ToExpr

inductive ExceptionKind where
  | base | arithmetic | zeroDivision | lookup | index | key | assertion
  | os | runtime | notImplemented | value | typeError
  | otherBaseException
  | group (leaves : List ExceptionKind)
  | withMessage (kind : ExceptionKind) (units : List Nat) (quoted : Bool)
  | custom (name : String × String) (ancestors : List (String × String)) (base : ExceptionKind)
  | registered (family : ExceptionKind) (additionalMatches : List (String × String))
  | registeredGroup (leafFamilies : List ExceptionKind) (additionalMatches : List (String × String))
  | callback (effectVariable : String) (exception : ExceptionKind)
  deriving ToExpr

def sameExceptionName (left right : String × String) : Bool :=
  left.1 == right.1 && left.2 == right.2

def ExceptionKind.selectorName : ExceptionKind → Option (String × String)
  | .base => some ("builtins", "Exception")
  | .arithmetic => some ("builtins", "ArithmeticError")
  | .zeroDivision => some ("builtins", "ZeroDivisionError")
  | .lookup => some ("builtins", "LookupError")
  | .index => some ("builtins", "IndexError")
  | .key => some ("builtins", "KeyError")
  | .assertion => some ("builtins", "AssertionError")
  | .os => some ("builtins", "OSError")
  | .runtime => some ("builtins", "RuntimeError")
  | .notImplemented => some ("builtins", "NotImplementedError")
  | .value => some ("builtins", "ValueError")
  | .typeError => some ("builtins", "TypeError")
  | .group _ => some ("builtins", "ExceptionGroup")
  | .custom name _ _ => some name
  | _ => none

def ExceptionKind.matches : ExceptionKind → ExceptionKind → Bool
  | .withMessage kind _ _, selector => kind.matches selector
  | .callback _ kind, selector => kind.matches selector
  | .registered family additional, selector =>
      family.matches selector || selector.selectorName.any (fun name => additional.any (sameExceptionName name))
  | .registeredGroup _ additional, selector =>
      selector.selectorName.any (fun name => additional.any (sameExceptionName name))
  | .custom name parents _, .custom expected _ _ => sameExceptionName name expected || parents.any (sameExceptionName expected)
  | .custom _ _ parentKind, selector => parentKind.matches selector
  | .otherBaseException, _ => false
  | _, .base
  | .arithmetic, .arithmetic | .zeroDivision, .arithmetic | .zeroDivision, .zeroDivision
  | .lookup, .lookup | .index, .lookup | .key, .lookup | .index, .index | .key, .key
  | .group _, .group _ => true
  | .assertion, .assertion | .os, .os | .runtime, .runtime | .notImplemented, .runtime
  | .notImplemented, .notImplemented | .value, .value | .typeError, .typeError => true
  | _, _ => false

def ExceptionKind.keyRepr : ExceptionKind → Bool
  | .key => true
  | .custom _ _ parent => parent.keyRepr
  | _ => false

-- Convert fixed message literals at elaboration time. The evaluator works
-- with code points and does not depend on the library's UTF-8 decoder.
elab "efct_literal_units " literal:str : term =>
  pure (toExpr (literal.getString.toList.map Char.toNat))

def ExceptionKind.leaves : ExceptionKind → List ExceptionKind
  | .group leaves => leaves
  | exception => [exception]

def ExceptionKind.nonemptyGroup : List ExceptionKind → Option ExceptionKind
  | [] => none
  | leaves => some (.group leaves)

-- The model can observe the distinction between naked and grouped exceptions
-- and the classes of their leaves. Exception identity and metadata are opaque.
def ExceptionKind.partition (exception : ExceptionKind) (selectors : List ExceptionKind) :
    Option ExceptionKind × Option ExceptionKind :=
  let selected := fun leaf => selectors.any leaf.matches
  match exception with
  | .group leaves =>
    (nonemptyGroup (leaves.filter selected), nonemptyGroup (leaves.filter (fun leaf => !selected leaf)))
  | leaf =>
    if selected leaf then (some (.group [leaf]), none) else (none, some leaf)

def ExceptionKind.suppress (exception : ExceptionKind) (selectors : List ExceptionKind) :
    Option ExceptionKind :=
  if selectors.any exception.matches then none else (exception.partition selectors).2

def ExceptionKind.merge : List ExceptionKind → Option ExceptionKind
  | [] => none
  | [exception] => some exception
  | exceptions => some (.group (exceptions.flatMap ExceptionKind.leaves))

def ExceptionKind.allowed (ordinary grouped : List ExceptionKind) (variables : List String) :
    ExceptionKind → Bool
  | .group leaves | .registeredGroup leaves _ => leaves.all (fun leaf => grouped.any leaf.matches)
  | .callback effectName _ => variables.any (· == effectName)
  | caught => ordinary.any caught.matches

def ExceptionKind.hasForeignGroup : ExceptionKind → Bool
  | .registeredGroup .. | .callback .. | .otherBaseException => true
  | .withMessage kind _ _ => kind.hasForeignGroup
  | _ => false

inductive Failure where
  | raised (exception : ExceptionKind)
  | unallowedExternal | diverged | callbackDiverged (effectVariable : String)
  | loopLimit | fallthrough | invalidValue

abbrev Eval := Except Failure

def Eval.mapM (convert : α → Eval β) : List α → Eval (List β)
  | [] => .ok []
  | value :: rest => (convert value).bind fun item =>
      (mapM convert rest).bind fun items => .ok (item :: items)

inductive Key where
  | integer (value : Int)
  | text (units : List Nat)
  | bytes (units : List Nat)
  | none
  deriving DecidableEq

abbrev ExecutionPath := List Nat

-- Callable inputs contain only data, so a closure cannot occur in its own
-- argument type. Keep the same observable data as the evaluator.
inductive CallbackData where
  | int (value : Int)
  | bool (value : Bool)
  | unit
  | sequence (kind : SequenceKind) (units : List Nat)
  | tuple (items : List CallbackData)
  | variadic (kind : Kind) (length : Nat) (integer : Nat → Int) (units : Nat → List Nat)
  | result (success : Bool) (payload : CallbackData)
  | frozenSet (elements : List Key)
  | mapping (entries : List (Key × CallbackData))
  | symbolicMap (kind : Kind) (contains : Key → Bool) (integer : Key → Int) (units : Key → List Nat)

structure SymbolicValues where
  integer : Nat → Int
  units : Nat → List Nat
  tupleLength : Nat → Nat
  tupleInteger : Nat → Nat → Int
  tupleUnits : Nat → Nat → List Nat
  setElements : Nat → List Key
  mapContains : Nat → Key → Bool
  mapInteger : Nat → Key → Int
  mapUnits : Nat → Key → List Nat

structure Inputs where
  values : SymbolicValues
  textMethod : TextMethod → List Nat → List Nat
  callableResult : Nat → List CallbackData → SymbolicValues
  assertionsEnabled : Bool
  recursionFuel : Nat
  externalResponse : ExecutionPath → Nat
  externalValues : ExecutionPath → SymbolicValues
  externalExceptionMatches : ExecutionPath → List (String × String)
  callbackException : ExecutionPath → ExceptionKind
  ambientException : ExecutionPath → Option ExceptionKind
  importCached : ExecutionPath → Bool

structure LoopLayout where
  firstSlot : Nat
  intCount : Nat
  boolCount : Nat
  sequences : List SequenceKind
  listCount : Nat
  deriving ToExpr

-- A closed view of the original Python AST over exact runtime data types.
inductive Term where
  | integer (value : Int)
  | boolean (value : Bool)
  | unit
  | opaque
  | result (success : Bool) (payload : Term)
  | resultPayload (success : Bool) (value : Term)
  | resultIsOk (value : Term)
  | setParameter (slot : Nat)
  | makeFrozenSet (elements : Term)
  | mapParameter (item : Kind) (slot : Nat)
  | makeMap (entries : Term)
  | lookupKey (mapping key : Term)
  | parameter (slot : Nat)
  | sequenceParameter (kind : SequenceKind) (slot : Nat)
  | sequenceLiteral (kind : SequenceKind) (units : List Nat)
  | tupleParameter (kind : Kind) (slot : Nat)
  | concatenate (left right : Term)
  | negate (operand : Term)
  | unwrap (operand : Term)
  | arithmetic (operator : Arithmetic) (left right : Term)
  | compare (relation : Relation) (left right : Term)
  | branch (condition yes no : Term)
  | emptyTuple
  | tupleCons (head tail : Term)
  | subscript (tuple index : Term)
  | tupleElement (tuple : Term) (position : Nat)
  | length (tuple : Term)
  | sum (tuple : Term)
  | append (list item : Term)
  | range (start stop step : Term)
  | forEach (iterator : Term) (slot : Nat) (body : Term)
  | forFold (iterator : Term) (layout : LoopLayout) (elementSlot : Nat)
      (initial body next : Term)
  | whileFold (layout : LoopLayout) (index : Nat) (ascending : Bool) (boundary : Int)
      (initial condition body next : Term)
  | leaveLoop (continuation : Term)
  | callRecursive (result : Kind) (arguments : Term)
  | recursion (result : Kind) (firstSlot count index : Nat) (ascending : Bool) (phases : Nat)
      (usePrefix : Bool) (arguments body : Term)
  | slot (index : Nat)
  | bind (index : Nat) (argument body : Term)
  | sequence (first next : Term)
  | attempt (index : Nat) (action success handler : Term)
  | exception (kind : ExceptionKind)
  | ambientException
  | describedException (kind : ExceptionKind) (message : Term)
  | exceptionString (value : Term)
  | raiseException (value : Term)
  | exceptionGroup (members : Term)
  | suppress (exceptionSlot residualSlot : Nat) (selectors : List ExceptionKind) (yes no : Term)
  | splitGroup (exceptionSlot matchedSlot residualSlot : Nat) (selectors : List ExceptionKind) (yes no : Term)
  | mergeGroup (residualSlot mergedSlot : Nat) (pending : List Nat) (yes no : Term)
  | handleException (index : Nat) (selectors : List ExceptionKind) (yes no : Term)
  | externalCall (permitted registered : Bool) (raises groupLeaves : List ExceptionKind)
      (diverges : Bool) (arguments result : Term)
  | importModule (initializer : Term)
  | textMethod (method : TextMethod) (operand : Term)
  | callableParameter (slot : Nat) (returns : Term)
  | effectCallableParameter (effectVariable : String) (permitted : Bool) (returns : Term)
  | function (firstSlot count : Nat) (body : Term)
  | invoke (callee arguments : Term)
  | assertionsEnabled
  | allowRaises (ordinary grouped : List ExceptionKind) (variables : List String) (body : Term)
  | allowDivergence (concrete : Bool) (variables : List String) (body : Term)
  | diverge
  | loopLimit
  | fallthrough
  | unmodeled
  deriving ToExpr

inductive Value where
  | int (value : Int)
  | bool (value : Bool)
  | unit
  | result (success : Bool) (payload : Value)
  | callable (run : ExecutionPath → List CallbackData → Eval CallbackData)
  | frozenSet (elements : List Key)
  | mapping (entries : List (Key × Value))
  | symbolicMap (kind : Kind) (contains : Key → Bool) (integer : Key → Int) (units : Key → List Nat)
  | immutableSequence (kind : SequenceKind) (units : List Nat)
  | tuple (values : List Value)
  | intList (values : List Int)
  | variadic (kind : Kind) (length : Nat) (integer : Nat → Int) (units : Nat → List Nat)
  | range (start step : Int) (length : Nat)
  | exception (kind : ExceptionKind)
  | opaque
  | loopExit (value : Value)

def Value.tupleElement (kind : Kind) (integer : Int) (units : List Nat) : Eval Value :=
  match kind with
  | .int => .ok (.int integer)
  | .bool => .ok (.bool (decide (integer ≠ 0)))
  | .unit => .ok .unit
  | .sequence kind => .ok (.immutableSequence kind units)
  | _ => .error .invalidValue

-- A foreign group can contain arbitrarily many leaves. Checking an escaping
-- group uses its declared leaf families, without opening the group object.
def externalGroup (families : List ExceptionKind)
    (additional : List (String × String)) : Option ExceptionKind :=
  match families with
  | [] => none
  | _ :: _ => some (.registeredGroup families additional)

def externalResult (result : Eval Value) (raises : List ExceptionKind) (group : Option ExceptionKind)
    (diverges registered : Bool)
    (units : List Nat) (additional : List (String × String)) (response : Nat) : Eval Value :=
  match raises with
  | [] =>
    match group with
    | none => if diverges && response != 0 then .error .diverged else result
    | some exception =>
      if response = 0 then .error (.raised exception)
      else if diverges && response != 1 then .error .diverged else result
  | caught :: rest =>
    if response = 0 then
      -- A registered boundary declares an exception family. The concrete
      -- subclass can match more handlers than its declared family does.
      let observed := if registered then .registered caught additional else caught
      .error (.raised (.withMessage observed units false))
    else externalResult result rest group diverges registered units additional (response - 1)

def Value.asKey : Value → Eval Key
  | .int value => .ok (.integer value)
  | .bool value => .ok (.integer (if value then 1 else 0))
  | .immutableSequence .text units => .ok (.text units)
  | .immutableSequence .bytes units => .ok (.bytes units)
  | .unit => .ok .none
  | _ => .error .invalidValue

def keysOf : List Value → Eval (List Key)
  | [] => .ok []
  | head :: tail => head.asKey.bind fun key =>
    (keysOf tail).bind fun keys => .ok (key :: keys)

def sameMembers (left right : List Key) : Bool :=
  let contained := fun (first second : List Key) =>
    first.all (fun key => second.any (fun candidate => decide (candidate = key)))
  contained left right && contained right left

def Value.freeze : Value → Eval Value
  | .tuple values => (keysOf values).bind fun keys => .ok (.frozenSet keys)
  | .variadic .int length value _ =>
      .ok (.frozenSet (List.ofFn fun (index : Fin length) => .integer (value index)))
  | .variadic .bool length value _ =>
      .ok (.frozenSet (List.ofFn fun (index : Fin length) => .integer (if value index == 0 then 0 else 1)))
  | .variadic .unit length _ _ => .ok (.frozenSet (List.replicate length .none))
  | .variadic (.sequence .text) length _ units =>
      .ok (.frozenSet (List.ofFn fun (index : Fin length) => .text (units index)))
  | .variadic (.sequence .bytes) length _ units =>
      .ok (.frozenSet (List.ofFn fun (index : Fin length) => .bytes (units index)))
  | _ => .error .invalidValue

def lookupEntry (key : Key) : List (Key × Value) → Eval Value
  | [] => .error (.raised .key)
  | (candidate, value) :: rest => if candidate = key then .ok value else lookupEntry key rest

def Value.lookupKey (key : Key) : Value → Eval Value
  | .mapping entries => lookupEntry key entries
  | .symbolicMap kind contains integer units =>
    if contains key then Value.tupleElement kind (integer key) (units key)
    else .error (.raised .key)
  | _ => .error .invalidValue

def buildMap (seen : List (Key × Value)) : List Value → Eval Value
  | [] => .ok (.mapping seen.reverse)
  | .tuple [key, value] :: rest =>
    key.asKey.bind fun key =>
      if seen.any (fun (candidate, _) => decide (candidate = key)) then .error (.raised .value)
      else buildMap ((key, value) :: seen) rest
  | _ => .error .invalidValue

def Value.resultPayload : Bool → Value → Eval Value
  | true, .result true payload | false, .result false payload => .ok payload
  | _, _ => .error .invalidValue

def Value.resultIsOk : Value → Eval Value
  | .result success _ => .ok (.bool success)
  | _ => .error .invalidValue

def Value.exceptionString (repr : List Nat → List Nat) (groupText : List Nat) : Value → Eval Value
  | .exception (.withMessage _ units quoted) =>
    .ok (.immutableSequence .text (if quoted then repr units else units))
  | .exception (.group _) => .ok (.immutableSequence .text groupText)
  | _ => .error .invalidValue

def Value.textMethod (method : List Nat → List Nat) : Value → Eval Value
  | .immutableSequence .text units => .ok (.immutableSequence .text (method units))
  | _ => .error .invalidValue

def CallbackData.toValue : Nat → CallbackData → Value
  | 0, _ => .opaque
  | _ + 1, .int value => .int value
  | _ + 1, .bool value => .bool value
  | _ + 1, .unit => .unit
  | _ + 1, .sequence kind units => .immutableSequence kind units
  | fuel + 1, .tuple items => .tuple (items.map (CallbackData.toValue fuel))
  | _ + 1, .variadic kind length integer units => .variadic kind length integer units
  | fuel + 1, .result success payload => .result success (payload.toValue fuel)
  | _ + 1, .frozenSet elements => .frozenSet elements
  | fuel + 1, .mapping entries => .mapping (entries.map fun (key, item) => (key, item.toValue fuel))
  | _ + 1, .symbolicMap kind contains integer units => .symbolicMap kind contains integer units

def Value.asCallbackData : Nat → Value → Eval CallbackData
  | 0, _ => .error .invalidValue
  | _ + 1, .int value => .ok (.int value)
  | _ + 1, .bool value => .ok (.bool value)
  | _ + 1, .unit => .ok .unit
  | _ + 1, .immutableSequence kind units => .ok (.sequence kind units)
  | fuel + 1, .tuple items =>
    (Eval.mapM (Value.asCallbackData fuel) items).bind fun data => .ok (.tuple data)
  | _ + 1, .variadic kind length integer units => .ok (.variadic kind length integer units)
  | fuel + 1, .result success payload =>
    (payload.asCallbackData fuel).bind fun data => .ok (.result success data)
  | _ + 1, .frozenSet elements => .ok (.frozenSet elements)
  | fuel + 1, .mapping entries =>
    let convert := fun (entry : Key × Value) =>
      (entry.2.asCallbackData fuel).bind fun data => .ok (entry.1, data)
    (Eval.mapM convert entries).bind fun data => .ok (.mapping data)
  | _ + 1, .symbolicMap kind contains integer units => .ok (.symbolicMap kind contains integer units)
  | _, _ => .error .invalidValue

def Value.invoke (path : ExecutionPath) (arguments : List CallbackData) : Value → Eval Value
  | .callable run => (run path arguments).bind (fun value => .ok (value.toValue 16))
  | _ => .error .invalidValue

def Value.asInt : Value → Eval Int
  | .int value => .ok value
  | _ => .error .invalidValue

def Value.unwrap : Value → Eval Value
  | .unit => .error .invalidValue
  | value => .ok value

def Value.isNone : Value → Bool
  | .unit => true
  | _ => false

def Value.asBool : Value → Eval Bool
  | .bool value => .ok value
  | _ => .error .invalidValue

def Value.asTuple : Value → Eval (List Value)
  | .tuple values => .ok values
  | _ => .error .invalidValue

def Value.length : Value → Eval Value
  | .tuple values => .ok (.int (Int.ofNat values.length))
  | .intList values => .ok (.int (Int.ofNat values.length))
  | .immutableSequence _ units => .ok (.int (Int.ofNat units.length))
  | .variadic _ length _ _ => .ok (.int (Int.ofNat length))
  | _ => .error .invalidValue

def sumIntegers (element : Nat → Int) : Nat → Int
  | 0 => 0
  | n + 1 => sumIntegers element n + element n

def sumValues : List Value → Eval Value
  | [] => .ok (.int 0)
  | value :: rest => value.asInt.bind fun head =>
      ((sumValues rest).bind Value.asInt).bind fun tail => .ok (.int (head + tail))

def Value.sum : Value → Eval Value
  | .tuple values => sumValues values
  | .intList values => .ok (.int values.sum)
  | .variadic .int length element _ => .ok (.int (sumIntegers element length))
  | _ => .error .invalidValue

def Value.appendItem : Value → Value → Eval Value
  | .tuple values, value => .ok (.tuple (values ++ [value]))
  | .intList values, .int value => .ok (.intList (values ++ [value]))
  | _, _ => .error .invalidValue

def Value.concatenate : Value → Value → Eval Value
  | .immutableSequence .text first, .immutableSequence .text second =>
      .ok (.immutableSequence .text (first ++ second))
  | .immutableSequence .bytes first, .immutableSequence .bytes second =>
      .ok (.immutableSequence .bytes (first ++ second))
  | _, _ => .error .invalidValue

def makeRange (start stop step : Int) : Eval Value :=
  if step = 0 then .error (.raised (ExceptionKind.withMessage .value (efct_literal_units "range() arg 3 must not be zero") false))
  else if step = 1 then .ok (.range start step (stop - start).toNat)
  else
    let distance := if step < 0 then start - stop else stop - start
    let stride := if step < 0 then -step else step
    .ok (.range start step ((distance + stride - 1) / stride).toNat)

def Value.iterationCount : Value → Eval Nat
  | .range _ _ count | .variadic _ count _ _ => .ok count
  | .tuple items => .ok items.length
  | _ => .error .invalidValue

def Value.iterationElement : Value → Nat → Eval Value
  | .range start step _, position => .ok (.int (start + Int.ofNat position * step))
  | .variadic kind _ integer units, position => tupleElement kind (integer position) (units position)
  | .tuple items, position =>
    match items[position]? with
    | some value => .ok value
    | none => .error .invalidValue
  | _, _ => .error .invalidValue

-- Normalize negative Python indices before looking up a tuple element.
def Value.atOffset : List Value → Int → Eval Value
  | [], _ => .error (.raised (ExceptionKind.withMessage .index (efct_literal_units "tuple index out of range") false))
  | first :: rest, offset => if offset = 0 then .ok first else atOffset rest (offset - 1)

def signedOffset (length : Nat) (index : Int) : Int :=
  if index < 0 then index + Int.ofNat length else index

def Value.subscript : Value → Int → Eval Value
  | .tuple values, index => atOffset values (signedOffset values.length index)
  | .variadic kind length integer units, index =>
      let offset := signedOffset length index
      if -(Int.ofNat length) ≤ index then
        if index < Int.ofNat length then tupleElement kind (integer offset.toNat) (units offset.toNat)
        else .error (.raised (ExceptionKind.withMessage .index (efct_literal_units "tuple index out of range") false))
      else .error (.raised (ExceptionKind.withMessage .index (efct_literal_units "tuple index out of range") false))
  | _, _ => .error .invalidValue

def Value.atPosition : List Value → Nat → Eval Value
  | [], _ => .error .invalidValue
  | first :: _, 0 => .ok first
  | _ :: rest, index + 1 => atPosition rest index

def extend (locals : Nat → Eval Value) (index : Nat) (value : Value) : Nat → Eval Value :=
  fun slot => if slot = index then .ok value else locals slot

attribute [simp] Value.asInt Value.asBool Value.asTuple

def Value.asException : Value → Eval ExceptionKind
  | .exception caught => .ok caught
  | _ => .error .invalidValue

def Value.optionalException : Value → Eval (Option ExceptionKind)
  | .unit => .ok none
  | .exception caught => .ok (some caught)
  | _ => .error .invalidValue

def Value.fromException : Option ExceptionKind → Value
  | some caught => .exception caught
  | none => .unit

def exceptionLeaves : List Value → Eval (List ExceptionKind)
  | [] => .ok []
  | value :: rest => value.asException.bind fun exception =>
      if exception.hasForeignGroup then .error .invalidValue else
      (exceptionLeaves rest).bind fun leaves => .ok (exception.leaves ++ leaves)

def loadExceptions (locals : Nat → Eval Value) : List Nat → Eval (List ExceptionKind)
  | [] => .ok []
  | slot :: rest => ((locals slot).bind Value.asException).bind fun exception =>
      (loadExceptions locals rest).bind fun pending => .ok (exception :: pending)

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

theorem bindAssoc (action : Eval α) (next : α → Eval β) (after : β → Eval γ) :
    (action.bind next).bind after = action.bind (fun value => (next value).bind after) := by
  cases action <;> rfl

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

def Eval.permitDivergence (concrete : Bool) (variables : List String) : Eval Value → Eval Value
  | .error .diverged => if concrete then .ok .unit else .error .diverged
  | .error (.callbackDiverged effectName) =>
    if concrete || variables.any (· == effectName) then .ok .unit else .error (.callbackDiverged effectName)
  | result => result

theorem permitDivergenceIf (concrete : Bool) (variables : List String)
    (condition : Prop) [Decidable condition]
    (yes no : Eval Value) :
    Eval.permitDivergence concrete variables (if condition then yes else no) =
      (if condition then yes.permitDivergence concrete variables else no.permitDivergence concrete variables) := by
  by_cases holds : condition <;> simp [holds]

theorem permitDiverged (concrete : Bool) (variables : List String) :
    Eval.permitDivergence concrete variables (.error .diverged) =
      (if concrete then .ok .unit else .error .diverged) := rfl

theorem permitCallbackDiverged (concrete : Bool) (variables : List String) (effectName : String) :
    Eval.permitDivergence concrete variables (.error (.callbackDiverged effectName)) =
      (if concrete || variables.any (· == effectName) then .ok .unit
        else .error (.callbackDiverged effectName)) := rfl

theorem permitDivergenceOk (concrete : Bool) (variables : List String) (value : Value) :
    Eval.permitDivergence concrete variables (.ok value) = .ok value := rfl

theorem attemptDiverged (success : α → Eval β) (handler : ExceptionKind → Eval β) :
    Eval.attempt success handler (.error .diverged) = .error .diverged := rfl

theorem attemptCallbackDiverged (success : α → Eval β) (handler : ExceptionKind → Eval β)
    (effectName : String) :
    Eval.attempt success handler (.error (.callbackDiverged effectName)) = .error (.callbackDiverged effectName) := rfl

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

abbrev RecursiveArgs := List Int
abbrev RecursiveFrame (σ : Type := RecursiveArgs) := σ × ExecutionPath
abbrev RecursiveCall (α : Type) (σ : Type := RecursiveArgs) := RecursiveFrame σ → Eval α

def rank (index : Nat) (ascending : Bool) (boundary : Int) (arguments : RecursiveArgs) : Nat :=
  let value := arguments[index]?.getD 0
  (if ascending then boundary - value else value - boundary).toNat

def recursionMeasure (index : Nat) (ascending : Bool) (phases : Nat)
    (arguments : RecursiveArgs) : Nat :=
  if phases = 0 then rank index ascending 0 arguments
  else phases * rank (index + 1) ascending 0 arguments + (arguments[0]?.getD 0).toNat

def Eval.callBelow (measure : RecursiveFrame σ → Nat) (previous : RecursiveFrame σ)
    (next : RecursiveCall α σ) (arguments : RecursiveFrame σ) : Eval α :=
  if measure arguments < measure previous then next arguments else .error .loopLimit

def Eval.recurse (step : RecursiveCall α σ → RecursiveCall α σ) (measure : RecursiveFrame σ → Nat) :
    Nat → RecursiveCall α σ
  | 0, _ => .error .loopLimit
  | fuel + 1, arguments => step (callBelow measure arguments (recurse step measure fuel)) arguments

-- An oracle stands for the exact results at smaller arguments. The step
-- must finish for any such results, and can only query it at a smaller rank.
theorem recurseCompleted [Inhabited α]
    (step : RecursiveCall α σ → RecursiveCall α σ) (measure : RecursiveFrame σ → Nat)
    (stepSafe : ∀ arguments (oracle : RecursiveFrame σ → α),
      (step (Eval.callBelow measure arguments (fun next => .ok (oracle next))) arguments).completed = true)
    (fuel : Nat) (arguments : RecursiveFrame σ) (bound : measure arguments < fuel) :
    (Eval.recurse step measure fuel arguments).completed = true := by
  induction fuel generalizing arguments with
  | zero => omega
  | succ fuel previous =>
    let oracle := fun next =>
      match Eval.recurse step measure fuel next with
      | .ok value => value
      | .error _ => default
    have agrees :
        Eval.callBelow measure arguments (Eval.recurse step measure fuel) =
        Eval.callBelow measure arguments (fun next => .ok (oracle next)) := by
      funext next
      unfold Eval.callBelow
      split
      next smaller =>
        have finished := previous next (by omega)
        cases result : Eval.recurse step measure fuel next with
        | ok value => simp [oracle, result]
        | error failure => simp [result, Eval.completed] at finished
      next => rfl
    rw [Eval.recurse, agrees]
    exact stepSafe arguments oracle

-- Every finite depth is checked. Exhausting this depth represents an
-- unfinished execution, so only a contract permitting divergence can use it.
def Eval.recursePrefix (step : RecursiveCall α σ → RecursiveCall α σ) : Nat → RecursiveCall α σ
  | 0, _ => .error .diverged
  | depth + 1, frame => step (recursePrefix step depth) frame

def Eval.prefixOracle (finished : Bool) (result : Int) : Eval Int :=
  if finished then .ok result else .error .diverged

def Eval.prefixSafe : Eval Int → Bool
  | .ok _ | .error .diverged => true
  | _ => false

theorem prefixSafeIf (condition : Prop) [Decidable condition] (yes no : Eval Int) :
    Eval.prefixSafe (if condition then yes else no) =
      (if condition then yes.prefixSafe else no.prefixSafe) := by
  by_cases holds : condition <;> simp [holds]

theorem prefixSafeOk (result : Int) : Eval.prefixSafe (.ok result) = true := rfl

theorem prefixSafeDiverged : Eval.prefixSafe (.error .diverged) = true := rfl

theorem recursePrefixSafe (step : RecursiveCall Int → RecursiveCall Int)
    (stepSafe : ∀ frame (finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int),
      (step (fun child => Eval.prefixOracle (finished child) (result child)) frame).prefixSafe = true)
    (depth : Nat) (frame : RecursiveFrame) :
    (Eval.recursePrefix step depth frame).prefixSafe = true := by
  induction depth generalizing frame with
  | zero => rfl
  | succ depth previous =>
    have agrees : Eval.recursePrefix step depth = fun child =>
        Eval.prefixOracle ((Eval.recursePrefix step depth child).completed)
          ((Eval.recursePrefix step depth child).toOption.getD 0) := by
      funext child
      have safe := previous child
      cases result : Eval.recursePrefix step depth child with
      | ok value => simp [Eval.prefixOracle, Eval.completed, Except.toOption]
      | error failure =>
        cases failure <;> simp_all [Eval.prefixOracle, Eval.prefixSafe, Eval.completed]
    rw [Eval.recursePrefix, agrees]
    exact stepSafe frame _ _

def Eval.raisingPrefixOracle (raised finished : Bool) (result : Int)
    (exception : ExceptionKind) : Eval Int :=
  if raised then .error (.raised exception) else Eval.prefixOracle finished result

def Eval.prefixAllows (allowed : ExceptionKind → Bool) : Eval Int → Bool
  | .error (.raised kind) => allowed kind
  | outcome => outcome.prefixSafe

theorem prefixAllowsIf (allowed : ExceptionKind → Bool) (condition : Prop) [Decidable condition]
    (yes no : Eval Int) :
    Eval.prefixAllows allowed (if condition then yes else no) =
      (if condition then yes.prefixAllows allowed else no.prefixAllows allowed) := by
  by_cases holds : condition <;> simp [holds]

theorem prefixAllowsOk (allowed : ExceptionKind → Bool) (result : Int) :
    Eval.prefixAllows allowed (.ok result) = true := rfl

theorem prefixAllowsDiverged (allowed : ExceptionKind → Bool) :
    Eval.prefixAllows allowed (.error .diverged) = true := rfl

theorem prefixAllowsRaised (allowed : ExceptionKind → Bool) (kind : ExceptionKind) :
    Eval.prefixAllows allowed (.error (.raised kind)) = allowed kind := rfl

def Eval.prefixRaised : Eval Int → Bool
  | .error (.raised _) => true
  | _ => false

def Eval.prefixException : Eval Int → ExceptionKind
  | .error (.raised kind) => kind
  | _ => .runtime

theorem recursePrefixAllows (step : RecursiveCall Int → RecursiveCall Int)
    (allowed : ExceptionKind → Bool)
    (stepSafe : ∀ frame (raised finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int)
      (exception : RecursiveFrame → ExceptionKind),
      (∀ child, raised child = true → allowed (exception child) = true) →
      (step (fun child => Eval.raisingPrefixOracle
        (raised child) (finished child) (result child) (exception child)) frame).prefixAllows allowed = true)
    (depth : Nat) (frame : RecursiveFrame) :
    (Eval.recursePrefix step depth frame).prefixAllows allowed = true := by
  induction depth generalizing frame with
  | zero => rfl
  | succ depth previous =>
    let childResult := Eval.recursePrefix step depth
    have agrees : childResult = fun child => Eval.raisingPrefixOracle
        (childResult child).prefixRaised (childResult child).completed
        ((childResult child).toOption.getD 0) (childResult child).prefixException := by
      funext child
      have safe := previous child
      change (childResult child).prefixAllows allowed = true at safe
      cases result : childResult child with
      | ok _ => rfl
      | error failure =>
        cases failure <;> first | rfl | simp [result, Eval.prefixAllows, Eval.prefixSafe] at safe
    rw [Eval.recursePrefix]
    change (step childResult frame).prefixAllows allowed = true
    rw [agrees]
    apply stepSafe
    intro child raised
    have safe := previous child
    change (childResult child).prefixAllows allowed = true at safe
    cases result : childResult child with
    | ok _ => simp [result, Eval.prefixRaised] at raised
    | error failure =>
      cases failure with
      | raised kind => simpa [result, Eval.prefixException, Eval.prefixAllows] using safe
      | _ => simp [result, Eval.prefixRaised] at raised

def recursiveResult (kind : Kind) (result : Int) : Value :=
  match kind with
  | .bool => .bool (result != 0)
  | .unit => .unit
  | _ => .int result

def Eval.runRecursion (step : RecursiveCall Int → RecursiveCall Int) (measure : RecursiveFrame → Nat)
    (arguments : RecursiveFrame) (resultKind : Kind) : Eval Value :=
  (recurse step measure (measure arguments + 1) arguments).bind fun result =>
    .ok (recursiveResult resultKind result)

def Eval.runRecursionPrefix (step : RecursiveCall Int → RecursiveCall Int)
    (depth : Nat) (frame : RecursiveFrame) (kind : Kind) : Eval Value :=
  (recursePrefix step (depth + 1) frame).bind fun result => .ok (recursiveResult kind result)

theorem completedRecursionPrefixAttempt (step : RecursiveCall Int → RecursiveCall Int)
    (depth : Nat) (frame : RecursiveFrame) (kind : Kind) (variables : List String)
    (next : Value → Eval Value) (handler : ExceptionKind → Eval Value)
    (stepSafe : ∀ frame (finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int),
      (step (fun child => Eval.prefixOracle (finished child) (result child)) frame).prefixSafe = true)
    (done : ∀ result, ((next (recursiveResult kind result)).permitDivergence true variables).completed = true) :
    ((Eval.attempt next handler (Eval.runRecursionPrefix step depth frame kind)).permitDivergence true variables).completed = true := by
  unfold Eval.runRecursionPrefix
  have safe := recursePrefixSafe step stepSafe (depth + 1) frame
  cases outcome : Eval.recursePrefix step (depth + 1) frame with
  | ok value => exact done value
  | error failure =>
    cases failure <;> simp_all [Eval.prefixSafe, Eval.permitDivergence, Eval.attempt, bindError, Eval.completed]

theorem completedRecursionPrefixRaises (step : RecursiveCall Int → RecursiveCall Int)
    (depth : Nat) (frame : RecursiveFrame) (kind : Kind) (variables : List String)
    (allowed : ExceptionKind → Bool)
    (stepSafe : ∀ frame (raised finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int)
      (exception : RecursiveFrame → ExceptionKind),
      (∀ child, raised child = true → allowed (exception child) = true) →
      (step (fun child => Eval.raisingPrefixOracle
        (raised child) (finished child) (result child) (exception child)) frame).prefixAllows allowed = true) :
    ((Eval.attempt Except.ok
        (fun kind => if allowed kind then .ok .unit else .error (.raised kind))
        (Eval.runRecursionPrefix step depth frame kind)).permitDivergence true variables).completed = true := by
  unfold Eval.runRecursionPrefix
  have safe := recursePrefixAllows step allowed stepSafe (depth + 1) frame
  cases outcome : Eval.recursePrefix step (depth + 1) frame with
  | ok value => rfl
  | error failure =>
    cases failure <;> simp_all [Eval.prefixAllows, Eval.prefixSafe, Eval.permitDivergence, Eval.attempt,
      bindError, Eval.completed]

theorem completedRecursionPrefixBind (step : RecursiveCall Int → RecursiveCall Int)
    (depth : Nat) (frame : RecursiveFrame) (kind : Kind) (variables : List String)
    (next : Value → Eval Value)
    (stepSafe : ∀ frame (finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int),
      (step (fun child => Eval.prefixOracle (finished child) (result child)) frame).prefixSafe = true)
    (done : ∀ result, ((next (recursiveResult kind result)).permitDivergence true variables).completed = true) :
    (Eval.permitDivergence true variables ((Eval.runRecursionPrefix step depth frame kind).bind next)).completed = true := by
  unfold Eval.runRecursionPrefix
  have safe := recursePrefixSafe step stepSafe (depth + 1) frame
  cases outcome : Eval.recursePrefix step (depth + 1) frame with
  | ok value => exact done value
  | error failure =>
    cases failure <;> simp_all [Eval.prefixSafe, Eval.permitDivergence, bindError, Eval.completed]

theorem completedRecursionPrefix (step : RecursiveCall Int → RecursiveCall Int)
    (depth : Nat) (frame : RecursiveFrame) (kind : Kind) (variables : List String)
    (stepSafe : ∀ frame (finished : RecursiveFrame → Bool) (result : RecursiveFrame → Int),
      (step (fun child => Eval.prefixOracle (finished child) (result child)) frame).prefixSafe = true) :
    ((Eval.runRecursionPrefix step depth frame kind).permitDivergence true variables).completed = true := by
  unfold Eval.runRecursionPrefix
  have safe := recursePrefixSafe step stepSafe (depth + 1) frame
  cases outcome : Eval.recursePrefix step (depth + 1) frame with
  | ok value => rfl
  | error failure =>
    cases failure <;> simp_all [Eval.prefixSafe, Eval.permitDivergence, bindError, Eval.completed]

theorem completedRecursionBind (step : RecursiveCall Int → RecursiveCall Int) (measure : RecursiveFrame → Nat)
    (arguments : RecursiveFrame) (resultKind : Kind) (next : Value → Eval α)
    (stepSafe : ∀ arguments (oracle : RecursiveFrame → Int),
      (step (Eval.callBelow measure arguments (fun next => .ok (oracle next))) arguments).completed = true)
    (done : ∀ result, (next (recursiveResult resultKind result)).completed = true) :
    Eval.completed ((Eval.runRecursion step measure arguments resultKind).bind next) = true := by
  unfold Eval.runRecursion
  have finished := recurseCompleted step measure stepSafe (measure arguments + 1) arguments (by omega)
  cases result : Eval.recurse step measure (measure arguments + 1) arguments with
  | ok value => simpa only [bindOk] using done value
  | error failure => simp [result, Eval.completed] at finished

theorem completedRecursion (step : RecursiveCall Int → RecursiveCall Int) (measure : RecursiveFrame → Nat)
    (arguments : RecursiveFrame) (resultKind : Kind)
    (stepSafe : ∀ arguments (oracle : RecursiveFrame → Int),
      (step (Eval.callBelow measure arguments (fun next => .ok (oracle next))) arguments).completed = true) :
    (Eval.runRecursion step measure arguments resultKind).completed = true := by
  unfold Eval.runRecursion
  have finished := recurseCompleted step measure stepSafe (measure arguments + 1) arguments (by omega)
  cases result : Eval.recurse step measure (measure arguments + 1) arguments with
  | ok value => rfl
  | error failure => simp [result, Eval.completed] at finished

theorem completedRecursionAttempt (step : RecursiveCall Int → RecursiveCall Int)
    (measure : RecursiveFrame → Nat) (arguments : RecursiveFrame) (resultKind : Kind)
    (next : Value → Eval α) (handler : ExceptionKind → Eval α)
    (stepSafe : ∀ arguments (oracle : RecursiveFrame → Int),
      (step (Eval.callBelow measure arguments (fun next => .ok (oracle next))) arguments).completed = true)
    (done : ∀ result, (next (recursiveResult resultKind result)).completed = true) :
    (Eval.attempt next handler (Eval.runRecursion step measure arguments resultKind)).completed = true := by
  unfold Eval.runRecursion
  have finished := recurseCompleted step measure stepSafe (measure arguments + 1) arguments (by omega)
  cases result : Eval.recurse step measure (measure arguments + 1) arguments with
  | ok value => exact done value
  | error failure => simp [result, Eval.completed] at finished

def Eval.finishLoop (step : RecursiveCall α σ → RecursiveCall α σ)
    (measure : RecursiveFrame σ → Nat) (arguments : RecursiveFrame σ) : Eval α :=
  recurse step measure (measure arguments + 1) arguments

def resumeLoop (next : σ → Eval Value) : Sum σ Value → Eval Value
  | .inl state => next state
  | .inr value => .ok value

theorem completedLoopBind [Inhabited σ]
    (step : RecursiveCall (Sum σ Value) σ → RecursiveCall (Sum σ Value) σ)
    (measure : RecursiveFrame σ → Nat) (arguments : RecursiveFrame σ) (next : σ → Eval Value)
    (stepSafe : ∀ arguments (oracle : RecursiveFrame σ → Sum σ Value),
      (step (Eval.callBelow measure arguments (fun next => .ok (oracle next))) arguments).completed = true)
    (done : ∀ result, (next result).completed = true) :
    Eval.completed ((Eval.finishLoop step measure arguments).bind (resumeLoop next)) = true := by
  unfold Eval.finishLoop
  letI : Inhabited (Sum σ Value) := ⟨.inl default⟩
  have finished := recurseCompleted step measure stepSafe (measure arguments + 1) arguments (by omega)
  cases result : Eval.recurse step measure (measure arguments + 1) arguments with
  | ok outcome =>
    cases outcome with
    | inl state => exact done state
    | inr _ => rfl
  | error failure => simp [result, Eval.completed] at finished

def integers : List Value → Eval RecursiveArgs
  | [] => .ok []
  | value :: rest => value.asInt.bind fun integer =>
      (integers rest).bind fun tail => .ok (integer :: tail)

def argumentLocals (previous : Nat → Eval Value) (firstSlot count : Nat)
    (arguments : List α) (fallback : α) (encode : α → Value) (slot : Nat) : Eval Value :=
  if !(decide (slot < firstSlot)) && decide (slot < firstSlot + count) then
    .ok (encode (arguments[slot - firstSlot]?.getD fallback))
  else previous slot

def recursiveLocals (previous : Nat → Eval Value) (firstSlot count : Nat)
    (arguments : RecursiveArgs) : Nat → Eval Value :=
  argumentLocals previous firstSlot count arguments 0 .int

def Eval.fold (step : Nat → σ → Eval σ) (initial : σ) : Nat → Eval σ
  | 0 => .ok initial
  | n + 1 => (fold step initial n).bind (step n)

theorem foldCompleted (step : Nat → σ → Eval σ) (initial : σ)
    (count : Nat) (every : ∀ index, index < count → ∀ state, (step index state).completed = true) :
    (Eval.fold step initial count).completed = true := by
  induction count with
  | zero => rfl
  | succ count previous =>
    have prefixOk := previous (fun index bound => every index (Nat.lt_trans bound (Nat.lt_succ_self count)))
    unfold Eval.fold
    cases prefixResult : Eval.fold step initial count with
    | ok state => exact every count (Nat.lt_succ_self count) state
    | error failure => simp [prefixResult, Eval.completed] at prefixOk

def Eval.foldUntil (step : Nat → σ → Eval (Sum σ Value)) (initial : σ) (count : Nat) :
    Eval (Sum σ Value) :=
  Eval.fold (fun index => resumeLoopStep (step index)) (.inl initial) count
where
  resumeLoopStep (step : σ → Eval (Sum σ Value)) : Sum σ Value → Eval (Sum σ Value)
    | .inl state => step state
    | .inr value => .ok (.inr value)

theorem completedFoldBind (step : Nat → σ → Eval (Sum σ Value))
    (initial : σ) (count : Nat) (next : σ → Eval Value)
    (every : ∀ index, index < count → ∀ state, (step index state).completed = true)
    (done : ∀ state, (next state).completed = true) :
    Eval.completed ((Eval.foldUntil step initial count).bind (resumeLoop next)) = true := by
  let advance := fun index => Eval.foldUntil.resumeLoopStep (step index)
  have finished := foldCompleted advance (.inl initial) count (by
    intro index bound state
    cases state with
    | inl state => exact every index bound state
    | inr _ => rfl)
  change Eval.completed ((Eval.fold advance (.inl initial) count).bind (resumeLoop next)) = true
  cases result : Eval.fold advance (.inl initial) count with
  | ok outcome =>
    cases outcome with
    | inl state => exact done state
    | inr _ => rfl
  | error failure => simp [result, Eval.completed] at finished

structure LoopState where
  integers : List Int
  booleans : List Bool
  sequences : List (List Nat)
  lists : List (List Int)
  deriving Inhabited

def intLists : List Value → Eval (List (List Int))
  | [] => .ok []
  | .intList items :: rest => (intLists rest).bind fun lists => .ok (items :: lists)
  | .tuple items :: rest => (integers items).bind fun items =>
      (intLists rest).bind fun lists => .ok (items :: lists)
  | _ => .error .invalidValue

def Value.asUnits : Value → Eval (List Nat)
  | .immutableSequence _ units => .ok units
  | _ => .error .invalidValue

def readLoopState : Value → Eval LoopState
  | .tuple [.tuple ints, .tuple bools, .tuple sequences, .tuple lists] =>
      (integers ints).bind fun ints =>
        (Eval.mapM Value.asBool bools).bind fun bools =>
          (Eval.mapM Value.asUnits sequences).bind fun sequences =>
            (intLists lists).bind fun lists => .ok ⟨ints, bools, sequences, lists⟩
  | _ => .error .invalidValue

def readLoopStep : Value → Eval (Sum LoopState Value)
  | .loopExit value => .ok (.inr value)
  | value => (readLoopState value).bind fun state => .ok (.inl state)

def testLoop (state : LoopState) (iterate : Unit → Eval (Sum LoopState Value)) :
    Value → Eval (Sum LoopState Value)
  | .bool test => if test then iterate () else .ok (.inl state)
  | .loopExit value => .ok (.inr value)
  | _ => .error .invalidValue

def loopLocals (previous : Nat → Eval Value) (layout : LoopLayout)
    (state : LoopState) (slot : Nat) : Eval Value :=
  let firstBool := layout.firstSlot + layout.intCount
  let firstSequence := firstBool + layout.boolCount
  let firstList := firstSequence + layout.sequences.length
  let readInt := recursiveLocals previous layout.firstSlot layout.intCount state.integers
  let readBool := argumentLocals readInt firstBool layout.boolCount state.booleans false .bool
  let readSequence := if !(decide (slot < firstSequence)) && decide (slot < firstList) then
    let index := slot - firstSequence
    .ok (.immutableSequence (layout.sequences[index]?.getD .text) (state.sequences[index]?.getD []))
  else readBool slot
  if !(decide (slot < firstList)) && decide (slot < firstList + layout.listCount) then
    .ok (.intList (state.lists[slot - firstList]?.getD []))
  else readSequence

def Arithmetic.eval (op : Arithmetic) (left right : Int) : Eval Value :=
  match op with
  | .add => .ok (.int (left + right))
  | .subtract => .ok (.int (left - right))
  | .multiply => .ok (.int (left * right))
  | .floorDivide =>
      if right = 0 then
        .error (.raised (.withMessage .zeroDivision (efct_literal_units "integer division or modulo by zero") false))
      else .ok (.int (Int.fdiv left right))
  | .modulo =>
      if right = 0 then
        .error (.raised (.withMessage .zeroDivision (efct_literal_units "integer modulo by zero") false))
      else .ok (.int (Int.fmod left right))

def Relation.eval (relation : Relation) (left right : Int) : Bool :=
  match relation with
  | .equal => decide (left = right)
  | .notEqual => decide (left ≠ right)
  | .less => decide (left < right)
  | .lessEqual => decide (left ≤ right)
  | .greater => decide (left > right)
  | .greaterEqual => decide (left ≥ right)
  | .sameNone | .differentNone => false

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
  | left, right =>
    match relation, left, right with
    | .sameNone, left, right => .ok (.bool (left.isNone && right.isNone))
    | .differentNone, left, right => .ok (.bool (!(left.isNone && right.isNone)))
    | .equal, .unit, right | .equal, right, .unit => .ok (.bool right.isNone)
    | .notEqual, .unit, right | .notEqual, right, .unit => .ok (.bool (!right.isNone))
    | .equal, .frozenSet left, .frozenSet right => .ok (.bool (sameMembers left right))
    | .notEqual, .frozenSet left, .frozenSet right => .ok (.bool (!(sameMembers left right)))
    | .equal, .bool left, .bool right => .ok (.bool (left == right))
    | .notEqual, .bool left, .bool right => .ok (.bool (left != right))
    | _, .int left, .int right => .ok (.bool (relation.eval left right))
    | _, .immutableSequence .text left, .immutableSequence .text right
    | _, .immutableSequence .bytes left, .immutableSequence .bytes right =>
        .ok (.bool (relation.ordered (compareUnits left right)))
    | _, _, _ => .error .invalidValue

-- An execution path distinguishes independent external responses, including
-- separate iterations or invocations of the same source operation.
def Term.eval (input : Inputs) (locals : Nat → Eval Value)
    (recursiveCall : RecursiveCall Int) (path : ExecutionPath) : Term → Eval Value
  | .integer value => .ok (.int value)
  | .boolean value => .ok (.bool value)
  | .unit => .ok .unit
  | .opaque => .ok .opaque
  | .result success payload =>
      (payload.eval input locals recursiveCall (0 :: path)).bind fun value => .ok (.result success value)
  | .resultPayload success value => (value.eval input locals recursiveCall (0 :: path)).bind (Value.resultPayload success)
  | .resultIsOk value => (value.eval input locals recursiveCall (0 :: path)).bind Value.resultIsOk
  | .setParameter index => .ok (.frozenSet (input.values.setElements index))
  | .makeFrozenSet elements => (elements.eval input locals recursiveCall (0 :: path)).bind Value.freeze
  | .mapParameter kind mapSlot =>
      .ok (.symbolicMap kind (input.values.mapContains mapSlot)
        (input.values.mapInteger mapSlot) (input.values.mapUnits mapSlot))
  | .makeMap entries =>
      ((entries.eval input locals recursiveCall (0 :: path)).bind Value.asTuple).bind (buildMap [])
  | .lookupKey mapping key =>
      (mapping.eval input locals recursiveCall (0 :: path)).bind fun mapping =>
        ((key.eval input locals recursiveCall (1 :: path)).bind Value.asKey).bind fun key =>
          mapping.lookupKey key
  | .parameter index => .ok (.int (input.values.integer index))
  | .sequenceParameter kind index => .ok (.immutableSequence kind (input.values.units index))
  | .sequenceLiteral kind units => .ok (.immutableSequence kind units)
  | .tupleParameter kind index =>
      .ok (.variadic kind (input.values.tupleLength index)
        (input.values.tupleInteger index) (input.values.tupleUnits index))
  | .concatenate left right =>
      (left.eval input locals recursiveCall (0 :: path)).bind fun lhs =>
        (right.eval input locals recursiveCall (1 :: path)).bind (Value.concatenate lhs)
  | .unwrap operand => (operand.eval input locals recursiveCall (0 :: path)).bind Value.unwrap
  | .negate operand => ((operand.eval input locals recursiveCall (0 :: path)).bind Value.asInt).bind fun value =>
      .ok (.int (-value))
  | .arithmetic operator left right =>
      ((left.eval input locals recursiveCall (0 :: path)).bind Value.asInt).bind fun lhs =>
        ((right.eval input locals recursiveCall (1 :: path)).bind Value.asInt).bind fun rhs =>
          operator.eval lhs rhs
  | .compare relation left right =>
      (left.eval input locals recursiveCall (0 :: path)).bind fun lhs =>
        (right.eval input locals recursiveCall (1 :: path)).bind (relation.compareValues lhs)
  | .branch condition yes no =>
      ((condition.eval input locals recursiveCall (0 :: path)).bind Value.asBool).bind fun truth =>
        if truth then yes.eval input locals recursiveCall (1 :: path) else no.eval input locals recursiveCall (2 :: path)
  | .emptyTuple => .ok (.tuple [])
  | .tupleCons head tail =>
      (head.eval input locals recursiveCall (0 :: path)).bind fun value =>
        ((tail.eval input locals recursiveCall (1 :: path)).bind Value.asTuple).bind fun rest =>
          .ok (.tuple (value :: rest))
  | .subscript tuple index =>
      (tuple.eval input locals recursiveCall (0 :: path)).bind fun values =>
        ((index.eval input locals recursiveCall (1 :: path)).bind Value.asInt).bind fun offset =>
          Value.subscript values offset
  | .tupleElement tuple position =>
      ((tuple.eval input locals recursiveCall (0 :: path)).bind Value.asTuple).bind fun values =>
        Value.atPosition values position
  | .length value => (value.eval input locals recursiveCall (0 :: path)).bind Value.length
  | .sum value => (value.eval input locals recursiveCall (0 :: path)).bind Value.sum
  | .append list item =>
      (list.eval input locals recursiveCall (0 :: path)).bind fun values =>
        (item.eval input locals recursiveCall (1 :: path)).bind values.appendItem
  | .range start stop step =>
      ((start.eval input locals recursiveCall (0 :: path)).bind Value.asInt).bind fun first =>
        ((stop.eval input locals recursiveCall (1 :: path)).bind Value.asInt).bind fun limit =>
          ((step.eval input locals recursiveCall (2 :: path)).bind Value.asInt).bind fun increment =>
            makeRange first limit increment
  | .forEach iterator elementSlot body =>
      (iterator.eval input locals recursiveCall (0 :: path)).bind fun iterable =>
        iterable.iterationCount.bind fun count =>
          Eval.iterate (fun index => (iterable.iterationElement index).bind fun item =>
            body.eval input (extend locals elementSlot item) recursiveCall (index :: 1 :: path)) count
  | .forFold iterator layout elementSlot initial body next =>
      (iterator.eval input locals recursiveCall (0 :: path)).bind fun iterable =>
        iterable.iterationCount.bind fun count =>
          ((initial.eval input locals recursiveCall (1 :: path)).bind readLoopState).bind fun initial =>
            let bound := loopLocals locals layout
            let step := fun index state => (iterable.iterationElement index).bind fun item =>
              let bodyLocals := extend (bound state) elementSlot item
              (body.eval input bodyLocals recursiveCall (index :: 2 :: path)).bind readLoopStep
            (Eval.foldUntil step initial count).bind (resumeLoop fun state =>
              next.eval input (bound state) recursiveCall (3 :: path))
  | .whileFold layout index ascending boundary initial condition body next =>
      ((initial.eval input locals recursiveCall (0 :: path)).bind readLoopState).bind fun initial =>
        let bound := loopLocals locals layout
        let step := fun again (frame : RecursiveFrame LoopState) =>
          let iterationLocals := bound frame.1
          (condition.eval input iterationLocals recursiveCall (0 :: frame.2)).bind
            (testLoop frame.1 fun _ =>
              ((body.eval input iterationLocals recursiveCall (1 :: frame.2)).bind readLoopStep).bind fun outcome =>
                match outcome with
                | .inl state => again (state, 2 :: frame.2)
                | .inr value => .ok (.inr value))
        (Eval.finishLoop step (fun frame => rank index ascending boundary frame.1.integers) (initial, 1 :: path)).bind
          (resumeLoop fun state => next.eval input (bound state) recursiveCall (2 :: path))
  | .leaveLoop continuation =>
      (continuation.eval input locals recursiveCall (0 :: path)).bind fun value => .ok (.loopExit value)
  | .callRecursive resultKind arguments =>
      ((arguments.eval input locals recursiveCall (0 :: path)).bind Value.asTuple).bind fun arguments =>
        (integers arguments).bind fun args =>
          (recursiveCall (args, 1 :: path)).bind fun value => .ok (recursiveResult resultKind value)
  | .recursion resultKind firstSlot count index ascending phases usePrefix arguments body =>
      ((arguments.eval input locals recursiveCall (0 :: path)).bind Value.asTuple).bind fun arguments =>
        (integers arguments).bind fun args =>
          let step := fun call (frame : RecursiveFrame) =>
            (body.eval input (recursiveLocals locals firstSlot count frame.1) call frame.2).bind Value.asInt
          if usePrefix then Eval.runRecursionPrefix step input.recursionFuel (args, 1 :: path) resultKind
          else Eval.runRecursion step (fun frame => recursionMeasure index ascending phases frame.1)
            (args, 1 :: path) resultKind
  | .slot index => locals index
  | .bind index argument body =>
      (argument.eval input locals recursiveCall (0 :: path)).bind fun value =>
        body.eval input (extend locals index value) recursiveCall (1 :: path)
  | .sequence first next => (first.eval input locals recursiveCall (0 :: path)).bind fun _ => next.eval input locals recursiveCall (1 :: path)
  | .attempt index action success handler =>
      Eval.attempt (fun value => success.eval input (extend locals index value) recursiveCall (1 :: path))
        (fun kind => handler.eval input (extend locals index (.exception kind)) recursiveCall (2 :: path))
        (action.eval input locals recursiveCall (0 :: path))
  | .exception kind => .ok (.exception kind)
  | .ambientException =>
    let missing := ExceptionKind.withMessage .runtime (efct_literal_units "No active exception to reraise") false
    .ok (.exception ((input.ambientException path).getD missing))
  | .describedException kind message =>
      (message.eval input locals recursiveCall (0 :: path)).bind fun
        | .immutableSequence .text units => .ok (.exception (.withMessage kind units kind.keyRepr))
        | _ => .error .invalidValue
  | .exceptionString value =>
      (value.eval input locals recursiveCall (0 :: path)).bind
        (Value.exceptionString (input.textMethod .repr) ((input.externalValues (1 :: path)).units 0))
  | .raiseException term =>
      (term.eval input locals recursiveCall (0 :: path)).bind fun
        | .exception kind => .error (.raised kind)
        | _ => .error .invalidValue
  | .exceptionGroup members =>
      ((members.eval input locals recursiveCall (0 :: path)).bind Value.asTuple).bind fun values =>
        (exceptionLeaves values).bind fun leaves => .ok (.exception (.group leaves))
  | .suppress exceptionSlot residualSlot selectors yes no =>
      ((locals exceptionSlot).bind Value.asException).bind fun exception =>
        if exception.hasForeignGroup then
          if selectors.any exception.matches then yes.eval input locals recursiveCall (1 :: path)
          else .error .invalidValue
        else
          match exception.suppress selectors with
          | none => yes.eval input locals recursiveCall (1 :: path)
          | some residual => no.eval input (extend locals residualSlot (.exception residual)) recursiveCall (2 :: path)
  | .splitGroup exceptionSlot matchedSlot residualSlot selectors yes no =>
      ((locals exceptionSlot).bind Value.optionalException).bind fun
        | none => no.eval input locals recursiveCall (2 :: path)
        | some caught =>
          -- A foreign group can supply custom split or derive methods.
          if caught.hasForeignGroup then .error .invalidValue
          else
            match caught.partition selectors with
            | (some matched, residual) =>
              let remaining := extend locals residualSlot (Value.fromException residual)
              yes.eval input (extend remaining matchedSlot (.exception matched)) recursiveCall (1 :: path)
            | (none, _) => no.eval input locals recursiveCall (2 :: path)
  | .mergeGroup residualSlot mergedSlot pending yes no =>
      ((locals residualSlot).bind Value.optionalException).bind fun residual =>
        (loadExceptions locals pending).bind fun pending =>
          let exceptions := residual.toList ++ pending
          if exceptions.any ExceptionKind.hasForeignGroup then .error .invalidValue
          else
            match ExceptionKind.merge exceptions with
            | none => yes.eval input locals recursiveCall (1 :: path)
            | some caught => no.eval input (extend locals mergedSlot (.exception caught)) recursiveCall (2 :: path)
  | .handleException index selectors yes no =>
      match locals index with
      | .ok (.exception kind) =>
          if selectors.any kind.matches then yes.eval input locals recursiveCall (1 :: path) else no.eval input locals recursiveCall (2 :: path)
      | _ => .error .invalidValue
  | .externalCall permitted registered raises groupLeaves diverges arguments returnTerm =>
      (arguments.eval input locals recursiveCall (0 :: path)).bind fun _ =>
        if permitted then
          let callPath := 1 :: path
          let values := input.externalValues callPath
          let returned := returnTerm.eval { input with values } locals recursiveCall (2 :: path)
          let additional := input.externalExceptionMatches callPath
          let group := externalGroup groupLeaves additional
          externalResult returned raises group diverges registered (values.units 0) additional
            (input.externalResponse callPath)
        else .error .unallowedExternal
  | .importModule initializer =>
      if input.importCached (0 :: path) then .ok .unit
      else initializer.eval input locals recursiveCall (1 :: path)
  | .textMethod method operand =>
      (operand.eval input locals recursiveCall (0 :: path)).bind (Value.textMethod (input.textMethod method))
  | .callableParameter index returns => .ok (.callable fun _ args =>
      let values := input.callableResult index args
      (returns.eval { input with values } locals recursiveCall []).bind (Value.asCallbackData 16))
  | .effectCallableParameter effectName permitted returns => .ok (.callable fun callPath _ =>
      if permitted then
        if input.externalResponse callPath = 0 then
          let values := input.externalValues callPath
          (returns.eval { input with values } locals recursiveCall (0 :: callPath)).bind (Value.asCallbackData 16)
        else if input.externalResponse callPath = 1 then
          .error (.raised (.callback effectName (input.callbackException callPath)))
        else .error (.callbackDiverged effectName)
      else .error .unallowedExternal)
  | .function firstSlot count body => .ok (.callable fun callPath args =>
      let bound := argumentLocals locals firstSlot count args .unit (CallbackData.toValue 16)
      (body.eval input bound (fun _ => .error .loopLimit) callPath).bind (Value.asCallbackData 16))
  | .invoke callee arguments =>
      (callee.eval input locals recursiveCall (0 :: path)).bind fun callee =>
        ((arguments.eval input locals recursiveCall (1 :: path)).bind Value.asTuple).bind fun arguments =>
          (Eval.mapM (Value.asCallbackData 16) arguments).bind fun args => callee.invoke (2 :: path) args
  | .assertionsEnabled => .ok (.bool input.assertionsEnabled)
  | .allowRaises ordinary grouped variables body =>
      Eval.attempt Except.ok
        (fun caught => if caught.allowed ordinary grouped variables then .ok .unit else .error (.raised caught))
        (body.eval input locals recursiveCall (0 :: path))
  | .allowDivergence concrete variables body =>
    (body.eval input locals recursiveCall (0 :: path)).permitDivergence concrete variables
  | .diverge => .error .diverged
  | .loopLimit => .error .loopLimit
  | .fallthrough => .error .fallthrough
  | .unmodeled => .error .invalidValue

def Total (program : Term) : Prop :=
  ∀ input : Inputs, (program.eval input (fun _ => .error .invalidValue) (fun _ => .error .loopLimit) []).completed = true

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
  | "is" => pure .sameNone
  | "is_not" => pure .differentNone
  | _ => throw "Unsupported comparison"

private structure AnnotationBindings where
  records : List (String × Kind) := []
  typingModules : List String := []
  typingNames : List (String × String) := []

private abbrev Symbols := List (String × (Kind × Term))

private def expect (expected : Kind) (value : Kind × Term) : Except String Term := do
  if value.1 == .never then return .sequence value.2 .unmodeled
  if value.1 == expected then return value.2
  if let .variadic element := expected then
    if let .tuple members := value.1 then
      if members.all (· == element) then return value.2
  if let .optional element := expected then
    if value.1 == element || value.1 == .unit then return value.2
  if let .optional element := value.1 then
    if element == expected then return .unwrap value.2
  if let .effectCallable parameters returns _ := expected then
    if value.1 == .pureCallable parameters returns then return value.2
    if let .effectCallable actualParameters actualReturns _ := value.1 then
      if actualParameters == parameters && actualReturns == returns then return value.2
  if let .result success failure := expected then
    if let .resultVariant isOk payload := value.1 then
      if payload == (if isOk then success else failure) then return value.2
  throw "Unexpected expression type"

private def Kind.underlying : Kind → Kind
  | .optional element => element
  | kind => kind

private def Kind.isScalar : Kind → Bool
  | .int | .bool | .unit | .sequence _ => true
  | _ => false

private def Kind.isCallbackData : Nat → Kind → Bool
  | 0, _ => false
  | fuel + 1, kind =>
    match kind with
    | .tuple members => members.all (Kind.isCallbackData fuel)
    | .record _ _ fields => fields.all (fun (_, field) => field.isCallbackData fuel)
    | .optional item => item.isCallbackData fuel
    | .result success failure => success.isCallbackData fuel && failure.isCallbackData fuel
    | .variadic item | .frozenSet item => item.isScalar
    | .map key item => key.isScalar && item.isScalar
    | kind => kind.isScalar

private def optionalKind : Kind → Kind
  | .optional element => .optional element
  | .unit => .unit
  | kind => .optional kind

private def binaryTerm (operator : Arithmetic) (left right : Kind × Term) :
    Except String (Kind × Term) := do
  if right.1 == .never then return (.never, .sequence left.2 (.sequence right.2 .unmodeled))
  if let .sequence kind := left.1.underlying then
    let .add := operator | throw "Expected sequence concatenation"
    return (.sequence kind, .concatenate (← expect (.sequence kind) left) (← expect (.sequence kind) right))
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

private def efctAttribute (json : Json) : Except String String := do
  unless (← kindOf json) == "attribute" && (← json.getObjValAs? String "context") == "load" &&
      (← loadedName (← json.getObjVal? "value")) == "efct" do
    throw "Expected an Efct attribute"
  json.getObjValAs? String "name"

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

private def AnnotationBindings.typingName (bindings : AnnotationBindings) (json : Json) : Option String := do
  if let .ok name := loadedName json then return ← bindings.typingNames.lookup name
  guard ((kindOf json).toOption == some "attribute" &&
    (json.getObjValAs? String "context").toOption == some "load")
  let moduleName ← ((json.getObjVal? "value").bind loadedName).toOption
  guard (bindings.typingModules.contains moduleName)
  (json.getObjValAs? String "name").toOption

private def annotation (records : AnnotationBindings) (fuel : Nat) (json : Json) : Except String Kind := do
  let fuel + 1 := fuel | throw "AST annotation is too deep"
  match ← kindOf json with
  | "name" =>
    match ← loadedName json with
    | "int" => pure .int
    | "bool" => pure .bool
    | "str" => pure (.sequence .text)
    | "bytes" => pure (.sequence .bytes)
    | name =>
      let some kind := records.records.lookup name | throw "Unsupported type annotation"
      return kind
  | "constant" =>
    unless (← kindOf (← json.getObjVal? "value")) == "none" do
      throw "Unsupported literal type annotation"
    return .unit
  | "binary" =>
    unless (← json.getObjValAs? String "operator") == "bit_or" do
      throw "Unsupported union type"
    let left ← annotation records fuel (← json.getObjVal? "left")
    let right ← annotation records fuel (← json.getObjVal? "right")
    match left, right with
    | .unit, element | element, .unit => return optionalKind element
    | _, _ => throw "Expected an optional type"
  | "subscript" =>
    let typeName ← json.getObjVal? "value"
    unless (← json.getObjValAs? String "context") == "load" do throw "Expected a type read"
    let slice ← json.getObjVal? "slice"
    let elements ←
      if (← kindOf slice) == "tuple" then slice.getObjValAs? (List Json) "elements"
      else pure [slice]
    if records.typingName typeName == some "Optional" then
      let [element] := elements | throw "Expected one optional type argument"
      return optionalKind (← annotation records fuel element)
    if (loadedName typeName).toOption == some "frozenset" then
      let [element] := elements | throw "Expected one frozenset element type"
      let kind ← annotation records fuel element
      unless kind.isScalar do throw "Unsupported frozenset element"
      return .frozenSet kind
    let name := (efctAttribute typeName).toOption
    if name == some "PureCallable" || name == some "EffectCallable" then
      let (parameters, result, effectName) ← match elements with
        | [parameters, result] =>
          if name == some "PureCallable" then pure (parameters, result, none)
          else throw "Expected an effect variable"
        | [parameters, result, effectName] =>
          if name == some "EffectCallable" then pure (parameters, result, some (← loadedName effectName))
          else throw "Unsupported callable effect annotation"
        | _ => throw "Expected callable argument and return types"
      unless (← kindOf parameters) == "list" do throw "Expected callable argument types"
      let returns ← annotation records fuel result
      let types ← (← parameters.getObjValAs? (List Json) "elements").mapM (annotation records fuel)
      unless types.length <= 16 && types.all (Kind.isCallbackData 16) && returns.isCallbackData 16 do
        throw "Expected an immutable data callback signature"
      return match effectName with
        | some effectVariable => .effectCallable types returns effectVariable
        | none => .pureCallable types returns
    if name == some "Result" || name == some "FrozenMap" then
      let [left, right] := elements | throw "Expected two type arguments"
      let first ← annotation records fuel left
      let second ← annotation records fuel right
      if name == some "Result" then return .result first second
      unless first.isScalar && second.isScalar do throw "Unsupported FrozenMap key or value"
      return .map first second
    unless (← loadedName typeName) == "tuple" do throw "Expected a tuple or Result annotation"
    if let [element, marker] := elements then
      if ((marker.getObjVal? "value").bind kindOf).toOption == some "ellipsis" then
        let kind ← annotation records fuel element
        match kind with
        | .int | .bool | .unit | .sequence _ => return .variadic kind
        | _ => throw "Unsupported variadic tuple element type"
    unless elements.length <= 16 do
      throw "Tuple type is too large"
    return .tuple (← elements.mapM (annotation records fuel))
  | _ => throw "Unsupported type annotation"

private def parameters (records : AnnotationBindings) (function : Json) : Except String (List (String × Kind)) := do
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
    return (← parameter.getObjValAs? String "name", ← annotation records 8 (← parameter.getObjVal? "annotation"))
  let names := entries.map Prod.fst
  unless names.eraseDups == names do
    throw "Duplicate parameter"
  return entries

-- A syntactic ranking candidate only guides the proof. The kernel checks
-- a strict decrease on all reachable recursive calls, including reassignment.
private partial def callSites (json : Json) : List (Json × List Json) :=
  match json with
  | .obj fields =>
    let here := do
      guard ((kindOf json).toOption == some "call")
      let callee ← (json.getObjVal? "callee").toOption
      let arguments ← (json.getObjValAs? (List Json) "arguments").toOption
      some (callee, arguments)
    here.toList ++ fields.toList.flatMap (fun (_, value) => callSites value)
  | .arr elements => elements.toList.flatMap callSites
  | _ => []

private partial def integerLiteral (expression : Json) : Option Int := do
  match (kindOf expression).toOption with
  | some "constant" =>
    let literal ← (expression.getObjVal? "value").toOption
    guard ((kindOf literal).toOption == some "int")
    (literal.getObjValAs? String "value").toOption >>= String.toInt?
  | some "unary" =>
    let value ← (expression.getObjVal? "operand").toOption >>= integerLiteral
    match (expression.getObjValAs? String "operator").toOption with
    | some "positive" => some value
    | some "negative" => some (-value)
    | _ => none
  | _ => none

private def rankDirection (parameter : String) (argument : Json) : Option Bool := do
  guard ((kindOf argument).toOption == some "binary")
  let left ← (argument.getObjVal? "left").toOption
  guard ((loadedName left).toOption == some parameter)
  let delta ← (argument.getObjVal? "right").toOption >>= integerLiteral
  guard (delta != 0)
  match (argument.getObjValAs? String "operator").toOption with
  | some "add" => some (delta > 0)
  | some "subtract" => some (delta < 0)
  | _ => none

private partial def readsName (name : String) (json : Json) : Bool :=
  (loadedName json).toOption == some name ||
    match json with
    | .obj fields => fields.toList.any (fun (_, value) => readsName name value)
    | .arr elements => elements.any (readsName name)
    | _ => false

private partial def testsName (name : String) (json : Json) : Bool :=
  ((json.getObjVal? "condition").toOption.any (readsName name)) ||
    match json with
    | .obj fields => fields.toList.any (fun (_, value) => testsName name value)
    | .arr elements => elements.any (testsName name)
    | _ => false

private def Kind.isRecursiveResult : Kind → Bool
  | .int | .bool | .unit => true
  | _ => false

private def encodeRecursiveResult (kind : Kind) (body : Term) : Term :=
  match kind with
  | .bool => .branch body (.integer 1) (.integer 0)
  | .unit => .sequence body (.integer 0)
  | _ => body

private def recursionRank (name : String) (formals : List (String × Kind)) (result : Kind)
    (body : List Json) : Option (Nat × Bool) := do
  let calls := (body.flatMap callSites).filterMap fun (callee, arguments) =>
    if (loadedName callee).toOption == some name then some arguments else none
  guard (!calls.isEmpty && formals.all (fun (_, kind) => kind == .int) && result.isRecursiveResult)
  let candidates := formals.zipIdx.filterMap fun ((parameter, _), index) => do
    let directions := calls.filterMap fun args => args[index]? >>= rankDirection parameter
    let direction ← directions.head?
    guard (directions.all (· == direction))
    some (index, direction)
  let ranked := candidates.find? fun (index, _) =>
    body.any (testsName (formals[index]?.map Prod.fst |>.getD ""))
  ranked.orElse fun _ => some (candidates.head?.getD (0, false))

private def slotSymbols (formals : List (String × Kind)) (firstSlot : Nat) : Symbols :=
  formals.zipIdx.map fun ((name, kind), index) => (name, (kind, .slot (firstSlot + index)))

private def tupleTerms (terms : List Term) : Term :=
  terms.foldr Term.tupleCons .emptyTuple

private def symbolicValue (fuel : Nat) (kind : Kind) (variables : List String := []) : StateM Nat Term := do
  let fuel + 1 := fuel | return .fallthrough
  match kind with
  | .int | .bool => do
    let index ← get
    modify (· + 1)
    let value := Term.parameter index
    return if kind == .int then value else .compare .notEqual value (.integer 0)
  | .unit => pure .unit
  | .opaque => pure .opaque
  | .optional element => do
    let index ← get
    modify (· + 1)
    return .branch (.compare .equal (.parameter index) (.integer 0)) .unit (← symbolicValue fuel element variables)
  | .sequence kind => do
    let index ← get
    modify (· + 1)
    return .sequenceParameter kind index
  | .variadic kind => do
    let index ← get
    modify (· + 1)
    return .tupleParameter kind index
  | .result success failure => do
    let index ← get
    modify (· + 1)
    return .branch (.compare .equal (.parameter index) (.integer 0))
      (.result true (← symbolicValue fuel success variables)) (.result false (← symbolicValue fuel failure variables))
  | .resultVariant success payload => return .result success (← symbolicValue fuel payload variables)
  | .map _ item => do
    let index ← get
    modify (· + 1)
    return .mapParameter item index
  | .frozenSet _ => do
    let index ← get
    modify (· + 1)
    return .setParameter index
  | .pureCallable _ returns => do
    let index ← get
    modify (· + 1)
    return .callableParameter index ((symbolicValue fuel returns).run' 0)
  | .effectCallable _ returns effectName =>
    return .effectCallableParameter effectName (variables.contains effectName) ((symbolicValue fuel returns).run' 0)
  | .never | .exception | .range | .localList _ _ => pure .fallthrough
  | .tuple members => do
    let terms ← members.mapM fun member => symbolicValue fuel member variables
    return tupleTerms terms
  | .record _ _ fields => do
    let terms ← fields.mapM (fun (_, kind) => symbolicValue fuel kind variables)
    return tupleTerms terms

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
  | constant (definition : Json)
  | class (definition : Json)
  | importedName (moduleName name : String)
  | importedModule (moduleName : String)
  | builtinLen
  | builtinSum
  | builtinStr
  | builtinPrint
  | builtinOpen
  | builtinFrozenSet
  | builtinRange
  | registered
  | other

private structure ModuleSources where
  project : Json
  registeredSymbols : List String

private def modeledModules : List String :=
  ["efct", "__future__", "typing", "contextlib", "builtins", "dataclasses", "io", "os", "random", "time"]

private def recordFields (definition : Json) : Except String (List Json) := do
  unless (← definition.getObjValAs? (List Json) "bases").isEmpty &&
      (← definition.getObjValAs? (List Json) "keywords").isEmpty do
    throw "Records must have no bases or metaclass"
  let [_, dataclass] ← definition.getObjValAs? (List Json) "decorators"
    | throw "Expected pure record decorators"
  unless (← kindOf dataclass) == "call" &&
      (← loadedName (← dataclass.getObjVal? "callee")) == "dataclass" &&
      (← dataclass.getObjValAs? (List Json) "arguments").isEmpty do
    throw "Expected a standard dataclass"
  let options ← (← dataclass.getObjValAs? (List Json) "keywords").mapM fun keyword => do
    let expression ← keyword.getObjVal? "value"
    let value ← expression.getObjVal? "value"
    unless (← kindOf expression) == "constant" && (← kindOf value) == "bool" &&
        (← value.getObjValAs? Bool "value") do
      throw "Expected an enabled dataclass option"
    keyword.getObjValAs? String "name"
  unless options.length == 2 && options.contains "frozen" && options.contains "slots" do
    throw "Expected a frozen slotted dataclass"
  let fields ← definition.getObjValAs? (List Json) "body"
  unless !fields.isEmpty && fields.length <= 16 && fields.all (fun field =>
      (kindOf field).toOption == some "field" && (field.getObjValAs? Bool "has_value").toOption == some false) do
    throw "Expected only required dataclass fields"
  return fields

-- Direct calls require an unambiguous global binding and a module layout
-- with no executable rebinding. Efct also checks runtime dependency identity.
private def moduleContractSpan (item : Json) : Option Json := do
  guard ((kindOf item).toOption == some "statement")
  let statement ← (item.getObjVal? "statement").toOption
  guard ((kindOf statement).toOption == some "assign")
  let #[target] ← (statement.getObjValAs? (Array Json) "targets").toOption | none
  guard ((storedName target).toOption == some "_efct")
  (statement.getObjVal? "span").toOption

private def globalBinding (items : List Json) (sources : ModuleSources) (name : String) :
    Except String (Option Binding) := do
  let mut bindings := []
  for item in items do
    match ← kindOf item with
    | "function" =>
      if (← item.getObjValAs? String "name") == name then
        bindings := Binding.function item :: bindings
    | "annotated_assignment" =>
      if (← storedName (← item.getObjVal? "target")) == name then
        bindings := Binding.constant item :: bindings
    | "class" =>
      let parents ← item.getObjValAs? (List Json) "bases"
      let body ← item.getObjValAs? (List Json) "body"
      if parents.isEmpty then
        let _ ← recordFields item
      else
        unless parents.length == 1 && (← item.getObjValAs? (List Json) "keywords").isEmpty &&
            (← item.getObjValAs? (List Json) "decorators").isEmpty &&
            body.all (fun entry => ["pass", "docstring"].contains ((kindOf entry).toOption.getD "")) do
          throw "Unsupported class in callable AST module"
      if (← item.getObjValAs? String "name") == name then
        bindings := Binding.class item :: bindings
    | "import" | "import_from" =>
      let fromImport := (← kindOf item) == "import_from"
      if fromImport then
        unless (← item.getObjValAs? Nat "level") == 0 do
          throw "Relative imports are unsupported"
      for imported in ← item.getObjValAs? (List Json) "names" do
        let importedName ← imported.getObjValAs? String "name"
        let alias ← imported.getObjValAs? (Option String) "alias"
        let moduleName ← if fromImport then item.getObjValAs? String "module" else pure importedName
        let registered := if fromImport then
          sources.registeredSymbols.contains (moduleName ++ "." ++ importedName)
        else sources.registeredSymbols.any (·.startsWith (moduleName ++ "."))
        unless modeledModules.contains moduleName || (sources.project.getObjVal? moduleName).isOk || registered do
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
        -- Declared initializers check expression statements separately. They
        -- do not introduce a supported global binding.
        unless items.any (fun item => (moduleContractSpan item).isSome) do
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

private def recordKinds (moduleName : String) (items : List Json) (sources : ModuleSources) :
    Except String AnnotationBindings := do
  let mut records : AnnotationBindings := {}
  let mut preceding := []
  for item in items do
    let itemKind ← kindOf item
    if itemKind == "import" || (itemKind == "import_from" &&
        (item.getObjValAs? String "module").toOption == some "typing") then
      for imported in ← item.getObjValAs? (List Json) "names" do
        let original ← imported.getObjValAs? String "name"
        if itemKind == "import" && original != "typing" then continue
        let name := (← imported.getObjValAs? (Option String) "alias").getD original
        match (globalBinding items sources name).toOption.bind id with
        | some (.importedModule "typing") =>
          records := { records with typingModules := name :: records.typingModules }
        | some (.importedName "typing" symbol) =>
          records := { records with typingNames := (name, symbol) :: records.typingNames }
        | _ => pure ()
    if (kindOf item).toOption == some "class" &&
        (item.getObjValAs? (List Json) "bases").toOption == some [] then
      let fields ← recordFields item
      let some (.importedName "dataclasses" "dataclass") ← globalBinding preceding.reverse sources "dataclass"
        | throw "Expected the standard dataclass binding"
      let [pureDecorator, _] ← item.getObjValAs? (List Json) "decorators"
        | throw "Expected a pure record"
      match ← kindOf pureDecorator with
      | "name" =>
        let name ← loadedName pureDecorator
        let some (.importedName "efct" "pure") ← globalBinding preceding.reverse sources name
          | throw "Expected the Efct pure decorator"
      | "attribute" =>
        let module ← loadedName (← pureDecorator.getObjVal? "value")
        let some (.importedModule "efct") ← globalBinding preceding.reverse sources module
          | throw "Expected the Efct import"
        unless (← pureDecorator.getObjValAs? String "name") == "pure" do
          throw "Expected the Efct pure decorator"
      | _ => throw "Unsupported record decorator"
      let name ← item.getObjValAs? String "name"
      unless (records.records.lookup name).isNone do throw "Duplicate record declaration"
      let fields ← fields.mapM fun field => do
        return (← field.getObjValAs? String "name",
          ← annotation records 8 (← field.getObjVal? "annotation"))
      let names := fields.map Prod.fst
      unless names.eraseDups == names do throw "Duplicate record field"
      records := { records with records := (name, .record moduleName name fields) :: records.records }
    preceding := item :: preceding
  return records

private structure Context where
  moduleName : String
  items : List Json
  sources : ModuleSources
  records : AnnotationBindings
  symbols : Symbols
  localNames : List String
  nextSlot : Nat
  activeFunctions : List (String × String)
  builtinLen : Bool
  builtinSum : Bool
  builtinStr : Bool
  builtinPrint : Bool
  allowedExternal : List String
  apiOperations : List Json
  registeredOperations : List Json
  builtinFrozenSet : Bool
  builtinRange : Bool
  builtinExceptions : Bool
  recursionPrefix : Bool
  currentException : Option Nat := none
  recursive : Bool := false
  recursiveGroup : List ((String × String) × Nat) := []
  loopListScope : Option (Nat × List Nat) := none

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

private def Flow.loopBody (flow : Flow) (outside : Context)
    (advance onBreak : Continuation) : Flow :=
  let restore := fun state : Context => { state with loopListScope := outside.loopListScope }
  { next := advance
    onContinue := some advance
    onBreak := some fun state fuel => do
      return .leaveLoop (← onBreak (restore state) fuel)
    onReturn := some fun state fuel value => do
      return .leaveLoop (← flow.returnValue (restore state) fuel value)
    onRaise := flow.onRaise.map fun resume state fuel slot => do
      return .leaveLoop (← resume (restore state) fuel slot) }

private def resolveTarget (context : Context) (callee : Json) :
    Except String (Option String × String × Binding) := do
  let lookup := fun name => do
    if context.localNames.contains name then
      throw "Calls through local values are unsupported"
    globalBinding context.items context.sources name
  let (moduleName, name, binding) ←
    match ← kindOf callee with
    | "name" =>
      let name ← loadedName callee
      match ← lookup name with
      | some (.importedName moduleName name) => pure (some moduleName, name, Binding.other)
      | some binding => pure (none, name, binding)
      | none =>
        if context.sources.registeredSymbols.contains name then pure (none, name, Binding.registered)
        else if name == "len" && context.builtinLen then pure (none, name, Binding.builtinLen)
        else if name == "sum" && context.builtinSum then pure (none, name, Binding.builtinSum)
        else if name == "str" && context.builtinStr then pure (none, name, Binding.builtinStr)
        else if name == "print" && context.builtinPrint then pure (none, name, Binding.builtinPrint)
        else if name == "open" && !context.sources.registeredSymbols.contains name then
          pure (none, name, Binding.builtinOpen)
        else if name == "frozenset" && context.builtinFrozenSet then pure (none, name, Binding.builtinFrozenSet)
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

private def globalDefinition (context : Context) (moduleName : Option String) (name : String)
    (binding : Binding) : Except String (Context × Option Binding) := do
  let some moduleName := moduleName | return (context, some binding)
  let items ← moduleItems (← context.sources.project.getObjValAs? String moduleName)
  let records ← recordKinds moduleName items context.sources
  return ({ context with moduleName, items, records }, ← globalBinding items context.sources name)

private def literalConstant (fuel : Nat) (expression : Json) : Bool := Id.run do
  let fuel + 1 := fuel | return false
  match (kindOf expression).toOption with
  | some "constant" => return true
  | some "tuple" =>
    return ((expression.getObjValAs? (List Json) "elements").toOption.any
      (fun items => items.all (literalConstant fuel)))
  | some "unary" =>
    return (integerLiteral expression).isSome
  | _ => return false

private def assignmentName (statement : Json) : Except String String := do
  let target ← if (← kindOf statement) == "assign" then do
    let #[target] ← statement.getObjValAs? (Array Json) "targets"
      | throw "Expected one local assignment target"
    pure target
  else statement.getObjVal? "target"
  storedName target

private def whileRanking (fuel : Nat) (condition : Json) : Option (String × Bool × Int) := do
  let fuel + 1 := fuel | none
  let kind ← (kindOf condition).toOption
  if kind == "boolean" then
    guard ((condition.getObjValAs? String "operator").toOption == some "and")
    let operands ← (condition.getObjValAs? (List Json) "values").toOption
    return ← operands.findSome? (whileRanking fuel)
  guard (kind == "compare")
  let [comparison] ← (condition.getObjValAs? (List String) "operators").toOption | none
  let [right] ← (condition.getObjValAs? (List Json) "comparators").toOption | none
  let left ← (condition.getObjVal? "left").toOption
  let (name, pivot, relation) ←
    if let some name := (loadedName left).toOption then
      some (name, ← integerLiteral right, comparison)
    else
      let reversed ← match comparison with
        | "less" => some "greater"
        | "greater" => some "less"
        | "less_equal" => some "greater_equal"
        | "greater_equal" => some "less_equal"
        | _ => none
      some (← (loadedName right).toOption, ← integerLiteral left, reversed)
  match relation with
  | "less" => some (name, true, pivot)
  | "less_equal" => some (name, true, pivot + 1)
  | "greater" => some (name, false, pivot)
  | "greater_equal" => some (name, false, pivot - 1)
  | _ => none

private structure CarriedLocals where
  integers : List String := []
  booleans : List String := []
  sequences : List (String × SequenceKind) := []

private def CarriedLocals.bindings (carried : CarriedLocals) : List (String × Kind) :=
  (carried.integers.map fun name => (name, .int)) ++
  (carried.booleans.map fun name => (name, .bool)) ++
  (carried.sequences.map fun (name, kind) => (name, .sequence kind))

private def CarriedLocals.layout (carried : CarriedLocals) (firstSlot listCount : Nat) : LoopLayout :=
  ⟨firstSlot, carried.integers.length, carried.booleans.length, carried.sequences.map Prod.snd,
    listCount⟩

private def carryLocals (assigned : List String) (context : Context) : Except String CarriedLocals := do
  let mut carried : CarriedLocals := {}
  for name in assigned.eraseDups do
    let some (kind, _) := context.symbols.lookup name | continue
    carried ← match kind with
      | .int => pure { carried with integers := carried.integers ++ [name] }
      | .bool => pure { carried with booleans := carried.booleans ++ [name] }
      | .sequence kind => pure { carried with sequences := carried.sequences ++ [(name, kind)] }
      | _ => throw "Unsupported loop-carried local type"
  return carried

private def Context.withLoopSlots (context : Context) (carried : CarriedLocals) : Context :=
  let bindings := carried.bindings
  let slots := slotSymbols bindings context.nextSlot
  { context with symbols := slots ++ context.symbols, nextSlot := context.nextSlot + bindings.length }

private def Context.canMutateList (context : Context) (owner : Nat) : Bool :=
  match context.loopListScope with
  | none => true
  | some (floor, carried) => owner >= floor || carried.contains owner

private def carriedLists (context : Context) (body : List Json) (assigned : List String) :
    Except String (List Nat) := do
  let hasAppend := (body.flatMap callSites).any (fun (callee, _) =>
    (kindOf callee).toOption == some "attribute" && (callee.getObjValAs? String "name").toOption == some "append")
  unless hasAppend do return []
  let live := (context.symbols.map Prod.fst).eraseDups.filterMap fun name => do
    let (kind, _) ← context.symbols.lookup name
    let .localList owner .int := kind | none
    guard (context.canMutateList owner)
    some (name, owner)
  unless live.all (fun (name, _) => !assigned.contains name) do
    throw "A loop with list mutation cannot rebind an existing list alias"
  return (live.map Prod.snd).eraseDups

private def Context.withListSlots (context : Context) (owners : List Nat) : Context :=
  let slots := owners.zipIdx
  let symbols := context.symbols.map fun (name, kind, value) =>
    let carried := do
      let .localList owner _ := kind | none
      let index ← slots.lookup owner
      some (Term.slot (context.nextSlot + index))
    (name, kind, carried.getD value)
  { context with symbols, nextSlot := context.nextSlot + owners.length }

private def carryLoopState (carried : CarriedLocals) (owners : List Nat) (context : Context) :
    Except String Term := do
  let read := fun (name : String) (kind : Kind) => do
    let some value := context.symbols.lookup name | throw "Expected a loop local"
    expect kind value
  let ints ← carried.integers.mapM fun name => read name .int
  let bools ← carried.booleans.mapM fun name => read name .bool
  let sequences ← carried.sequences.mapM fun (name, kind) => read name (.sequence kind)
  let lists ← owners.mapM fun owner => do
    let some (_, _, term) := context.symbols.find? (fun (_, kind, _) => kind == .localList owner .int)
      | throw "A carried list has no live binding"
    return term
  return tupleTerms [tupleTerms ints, tupleTerms bools, tupleTerms sequences, tupleTerms lists]

private def builtinException (context : Context) (name : String) : Except String ExceptionKind := do
  unless context.builtinExceptions do
    throw "A registered external symbol can override a builtin exception"
  match name with
  | "Exception" => pure .base
  | "ExceptionGroup" => pure (.group [])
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

private def apiKind (fuel : Nat) (json : Json) : Except String Kind := do
  let fuel + 1 := fuel | throw "External value type is too deep"
  let argument := fun _ : Unit => do apiKind fuel (← json.getObjVal? "args")
  match ← kindOf json with
  | "unit" => return .unit
  | "bool" => return .bool
  | "int" => return .int
  | "str" => return .sequence .text
  | "bytes" => return .sequence .bytes
  | "opaque" => return .opaque
  | "tuple" => return .tuple (← (← json.getObjValAs? (List Json) "args").mapM (apiKind fuel))
  | "variadic" => return .variadic (← argument ())
  | "optional" => return .optional (← argument ())
  | "frozen_set" => return .frozenSet (← argument ())
  | kind =>
    unless kind == "result" || kind == "frozen_map" do throw "Unsupported external value type"
    let [left, right] ← json.getObjValAs? (List Json) "args" | throw "Expected two external type arguments"
    let first ← apiKind fuel left
    let second ← apiKind fuel right
    return if kind == "result" then .result first second else .map first second

private def decodeApiCall (context : Context) (moduleName : Option String) (name : String)
    (callee : Json) (args : List Json) (values : List (Kind × Term)) :
    Except String (Option (Kind × Term)) := do
  let key := moduleName.map (· ++ "." ++ name) |>.getD name
  if moduleName.any (fun name => (context.sources.project.getObjVal? name).isOk) then return none
  if (loadedName callee).toOption.any (fun alias => alias != key && context.sources.registeredSymbols.contains alias) then
    throw "An external symbol makes the imported alias ambiguous"
  let registered := context.sources.registeredSymbols.contains key
  let table := if registered then context.registeredOperations else context.apiOperations
  let matching := table.filter (fun operation =>
    (operation.getObjValAs? String "name").toOption == some key)
  if matching.isEmpty then
    if registered then throw "The external symbol has no usable proof contract"
    return none
  for operation in matching do
    let kinds ← (← operation.getObjValAs? (List Json) "parameters").mapM (apiKind 16)
    unless kinds.length == values.length do continue
    let parameters := (kinds.zip values).mapM fun (expected, value) => do
      if let .variadic element := expected then
        if let .tuple members := value.1 then
          if members.all (· == element) then return value.2
      expect expected value
    let .ok arguments := parameters | continue
    if let some mode ← operation.getObjValAs? (Option Json) "mode" then
      let parameter ← mode.getObjValAs? Nat "parameter"
      let some arg := args[parameter]? | throw "Missing API mode"
      unless (← kindOf arg) == "constant" do throw "Expected a literal API mode"
      let literal ← arg.getObjVal? "value"
      unless (← kindOf literal) == "str" do throw "Expected a string API mode"
      let accepted ← mode.getObjValAs? (List String) "literals"
      unless accepted.contains (← literal.getObjValAs? String "value") do continue
    let result ← apiKind 16 (← operation.getObjVal? "returns")
    let effects ← operation.getObjValAs? (List String) "external"
    let permitted := effects.all context.allowedExternal.contains
    let decodeException := fun name : String => do
      let ["builtins", builtin] := name.splitOn "." | throw "Unsupported API exception"
      builtinException context builtin
    let raises ← (← operation.getObjValAs? (List String) "raises").mapM decodeException
    let groupLeaves ← (← operation.getObjValAs? (List String) "group_leaves").mapM decodeException
    let diverges ← operation.getObjValAs? Bool "diverges"
    let returned := (symbolicValue 40 result).run' 0
    return some (result, .externalCall permitted registered raises groupLeaves diverges
      (tupleTerms arguments) returned)
  throw "Arguments do not match a modeled API signature"

private def exceptionClass (fuel : Nat) (context : Context) (expression : Json) :
    Except String ExceptionKind := do
  let fuel + 1 := fuel | throw "Exception hierarchy is too deep"
  let lookup := fun name => do
    if context.localNames.contains name then
      throw "Exception type is shadowed by a local binding"
    globalBinding context.items context.sources name
  let (moduleName, name, binding) ← match ← kindOf expression with
    | "name" => do
      let name ← loadedName expression
      match ← lookup name with
      | some (.importedName moduleName original) => pure (some moduleName, original, none)
      | binding => pure (none, name, binding)
    | "attribute" => do
      unless (← expression.getObjValAs? String "context") == "load" do
        throw "Expected an exception class read"
      let root ← loadedName (← expression.getObjVal? "value")
      let some (.importedModule moduleName) ← lookup root | throw "Expected an absolute exception import"
      pure (some moduleName, ← expression.getObjValAs? String "name", none)
    | _ => throw "Unsupported exception class"
  if moduleName == some "builtins" then return ← builtinException context name
  let (context, binding) ← match moduleName with
    | some moduleName => do
      let items ← moduleItems (← context.sources.project.getObjValAs? String moduleName)
      pure ({ context with moduleName, items, localNames := [] },
        ← globalBinding items context.sources name)
    | none => pure (context, binding)
  if let some (.class definition) := binding then
    let [base] ← definition.getObjValAs? (List Json) "bases" | throw "Expected one exception base"
    let preceding := context.items.takeWhile (· != definition)
    let parentClass ← exceptionClass fuel { context with items := preceding, localNames := [] } base
    let id := (context.moduleName, name)
    match parentClass with
    | .custom parent ancestors builtin => return .custom id (parent :: ancestors) builtin
    | .group _ => throw "Custom exception groups are unsupported"
    | builtin => return .custom id [] builtin
  if moduleName.isNone && binding.isNone then return ← builtinException context name
  throw "Expected an exception class"

private def contractException (context : Context) (qualified : String) : Except String ExceptionKind := do
  let name :: moduleParts := (qualified.splitOn ".").reverse | throw "Missing exception name"
  let moduleName := String.intercalate "." moduleParts.reverse
  if moduleName == "builtins" then return ← builtinException context name
  let scope ← if moduleName.isEmpty || moduleName == context.moduleName then pure context else do
    let items ← moduleItems (← context.sources.project.getObjValAs? String moduleName)
    pure { context with moduleName, items }
  let binding ← globalBinding scope.items scope.sources name
  let some (.class _) := binding | throw "Expected a declared exception class"
  exceptionClass 8 scope (.mkObj [("kind", toJson "name"), ("context", toJson "load"),
    ("identifier", toJson name)])

private def exceptionSelectors (context : Context) (handler : Json) :
    Except String (List ExceptionKind) := do
  if (← kindOf handler) == "bare" then
    return [.base]
  let selector ← handler.getObjVal? "exception"
  if (← kindOf selector) == "tuple" then
    let elements ← selector.getObjValAs? (List Json) "elements"
    elements.mapM (exceptionClass 8 context)
  else
    return [← exceptionClass 8 context selector]

private def suppressionArguments (context : Context) (item : Json) :
    Except String (List Json × Option String) := do
  unless !(context.sources.project.getObjVal? "contextlib").isOk do
    throw "Expected the standard context manager"
  let target ← match ← kindOf item with
    | "unbound" => pure none
    | "bound" => some <$> storedName (← item.getObjVal? "target")
    | _ => throw "Unsupported context manager target"
  let expression ← item.getObjVal? "context"
  unless (← kindOf expression) == "call" &&
      (← expression.getObjValAs? (List Json) "keywords").isEmpty do
    throw "Expected a direct context manager call"
  let (moduleName, name, _) ← resolveTarget context (← expression.getObjVal? "callee")
  unless moduleName == some "contextlib" && name == "suppress" do
    throw "Unsupported context manager"
  let arguments ← expression.getObjValAs? (List Json) "arguments"
  unless !arguments.isEmpty do throw "Expected an exception selector"
  return (arguments, target)

private def resultPattern (case : Json) : Except String (Bool × Option String) := do
  unless (← case.getObjVal? "guard") == .null do throw "Guarded Result patterns are unsupported"
  let pattern ← case.getObjVal? "pattern"
  unless (← kindOf pattern) == "class" &&
      (← pattern.getObjValAs? (List Json) "keyword_patterns").isEmpty do
    throw "Expected a positional Result pattern"
  let success ← match ← efctAttribute (← pattern.getObjVal? "class") with
    | "Ok" => pure true
    | "Err" => pure false
    | _ => throw "Expected Ok or Err"
  let binding ← match ← pattern.getObjValAs? (List Json) "positional" with
    | [] => pure none
    | [payload] =>
      match ← kindOf payload with
      | "wildcard" => pure none
      | "capture" => some <$> payload.getObjValAs? String "name"
      | _ => throw "Expected a Result payload name or wildcard"
    | _ => throw "Too many Result patterns"
  return (success, binding)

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
    | "match" =>
      let cases ← statement.getObjValAs? (List Json) "cases"
      let names ← cases.mapM fun case => do
        let (_, binding) ← resultPattern case
        return binding.toList ++ (← localNames fuel (← case.getObjValAs? (List Json) "body"))
      return names.flatten
    | "with" =>
      let items ← statement.getObjValAs? (List Json) "items"
      let targets ← items.filterMapM fun item => do
        if (← kindOf item) == "bound" then
          return some (← storedName (← item.getObjVal? "target"))
        return none
      return targets ++ (← localNames fuel (← statement.getObjValAs? (List Json) "body"))
    | "try" | "try_star" =>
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

private def eagerFailure : List (Kind × Term) → Option Term
  | [] => none
  | (.never, term) :: _ => some (.sequence term .unmodeled)
  | (_, term) :: rest => (eagerFailure rest).map (Term.sequence term)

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
    return if offset < 0 then .never else members[offset.toNat]?.getD .never
  let first :: _ := members | return .never
  unless members.all (· == first) do
    throw "Dynamic tuple indices require homogeneous elements"
  return first

private abbrev FunctionKey := String × String

private structure RecursionMember where
  scope : Context
  key : FunctionKey
  formals : List (String × Kind)
  result : Kind
  body : List Json
  calls : List (FunctionKey × List Json)

private def recursionMember (scope : Context) (name : String) (definition : Json) :
    Except String RecursionMember := do
  let formals ← parameters scope.records definition
  let result ← annotation scope.records 8 (← definition.getObjVal? "returns")
  unless result.isRecursiveResult && formals.all (fun (_, kind) => kind == .int) do
    throw "Unsupported recursive function signature"
  let body ← definition.getObjValAs? (List Json) "body"
  let locals ← localNames 32 body
  let scope := { scope with localNames := formals.map Prod.fst ++ locals }
  let calls := (body.flatMap callSites).filterMap fun (callee, arguments) => do
    let (moduleName, target, binding) ← (resolveTarget scope callee).toOption
    let globalFunction := match binding with
      | .function _ => true
      | .other => moduleName.any (fun moduleName => (scope.sources.project.getObjVal? moduleName).isOk)
      | _ => false
    if globalFunction then some ((moduleName.getD scope.moduleName, target), arguments) else none
  return { scope, key := (scope.moduleName, name), formals, result, body, calls }

private def loadRecursionMember (scope : Context) (key : FunctionKey) :
    Except String RecursionMember := do
  let (moduleName, name) := key
  let scope ← if scope.moduleName == moduleName then pure scope else do
    let items ← moduleItems (← scope.sources.project.getObjValAs? String moduleName)
    let records ← recordKinds moduleName items scope.sources
    pure { scope with moduleName, items, records }
  let some (.function definition) ← globalBinding scope.items scope.sources name
    | throw "Expected a project function"
  recursionMember scope name definition

-- Compute the component containing the entry. A missing member is never
-- assumed to terminate. Any call to it must still be decoded and proved.
private def mutualComponent (entry : RecursionMember) : List RecursionMember := Id.run do
  let mut reachable := [entry]
  let mut seen := [entry.key]
  let mut pending := entry.calls.map Prod.fst
  for _ in [:24] do
    let targets := pending.eraseDups.filter (fun key => !seen.contains key)
    if targets.isEmpty then break
    if seen.length + targets.length > 24 then return []
    seen := seen ++ targets
    let loaded := targets.filterMap (fun target => (loadRecursionMember entry.scope target).toOption)
    reachable := reachable ++ loaded
    pending := loaded.flatMap (fun member => member.calls.map Prod.fst)
  let mut component := [entry.key]
  for _ in [:reachable.length] do
    let predecessors := reachable.filterMap fun member =>
      if !component.contains member.key && member.calls.any (fun (target, _) => component.contains target)
      then some member.key else none
    if predecessors.isEmpty then break
    component := component ++ predecessors
  return reachable.filter (fun member => component.contains member.key)

private def mutualRank (members : List RecursionMember) : Nat × Bool := Id.run do
  let keys := members.map (·.key)
  let width := members.foldl (fun count member => min count member.formals.length) 16
  let candidates := (List.range width).flatMap fun index =>
    let directions := members.flatMap fun member =>
      let parameter := member.formals[index]?.map Prod.fst |>.getD ""
      member.calls.filterMap fun (target, arguments) =>
        if keys.contains target then arguments[index]? >>= rankDirection parameter else none
    [false, true].map fun direction =>
      ((index, direction), (directions.filter (· == direction)).length)
  let best := candidates.foldl (fun best candidate =>
    if candidate.2 > best.2 then candidate else best) ((0, false), 0)
  return best.1

-- Calls that pass the ranking argument unchanged go to a lower phase.
-- The order is a proof hint; the checked measure also covers the other edges.
private def orderPhases (members : List RecursionMember) (index : Nat) : List RecursionMember := Id.run do
  let mut remaining := members
  let mut ordered := []
  for _ in [:members.length] do
    let keys := remaining.map (·.key)
    let leaf := remaining.find? fun member =>
      let parameter := member.formals[index]?.map Prod.fst
      !(member.calls.any fun (target, arguments) =>
        keys.contains target && parameter.isSome &&
          (arguments[index]? >>= fun arg => (loadedName arg).toOption) == parameter)
    let some member := leaf | return ordered ++ remaining
    ordered := ordered ++ [member]
    remaining := remaining.filter (fun other => other.key != member.key)
  return ordered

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
    let name ← loadedName json
    if let some value := context.symbols.lookup name then return value
    let (moduleName, name, binding) ← resolveTarget context json
    let (scope, definition) ← globalDefinition context moduleName name binding
    if let some (.constant value) := definition then return ← decodeConstant scope fuel value
    let some (.function function) := definition | throw "Expected a project function value"
    let key := (scope.moduleName, name)
    if context.activeFunctions.contains key || context.activeFunctions.length >= 5 then
      throw "Recursive callback reference"
    let records := scope.records
    let items := scope.items
    let formals ← parameters records function
    let kind ← annotation records 8 (← function.getObjVal? "returns")
    unless formals.all (fun (_, parameter) => parameter.isCallbackData 16) && kind.isCallbackData 16 do
      throw "Expected an immutable data callback signature"
    let firstSlot := context.nextSlot + 16
    let (body, ranking) ← decodeCallee context key items records function formals firstSlot kind fuel
    let body := match ranking with
      | some (index, ascending) =>
        let arguments := (List.range formals.length).map (fun index => Term.slot (firstSlot + index))
        Term.recursion kind firstSlot formals.length index ascending 0 context.recursionPrefix (tupleTerms arguments)
          (encodeRecursiveResult kind body)
      | none => body
    return (.pureCallable (formals.map Prod.snd) kind, .function firstSlot formals.length body)
  | "tuple" =>
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected a tuple expression"
    let elements ← json.getObjValAs? (List Json) "elements"
    unless elements.length <= 16 do
      throw "Tuple is too large"
    let values ← decodeOperands context fuel elements
    if let some failure := eagerFailure values then return (.never, failure)
    return (.tuple (values.map Prod.fst), (values.map Prod.snd).foldr Term.tupleCons .emptyTuple)
  | "attribute" =>
    if let .ok (some moduleName, name, binding) := resolveTarget context json then
      if let .ok (scope, some (.constant value)) := globalDefinition context (some moduleName) name binding then
        return ← decodeConstant scope fuel value
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected a record field read"
    let (kind, value) ← child "value"
    let name ← json.getObjValAs? String "name"
    match kind with
    | .record _ _ fields =>
      let some ((_, kind), index) := fields.zipIdx.find? (fun ((field, _), _) => field == name)
        | throw "Unknown record field"
      return (kind, .tupleElement value index)
    | .resultVariant success payload =>
      unless name == (if success then "value" else "error") do throw "Unknown Result field"
      return (payload, .resultPayload success value)
    | _ => throw "Expected a record or a known Result variant"
  | "subscript" =>
    unless (← json.getObjValAs? String "context") == "load" do
      throw "Expected to read a tuple element"
    let (kind, tuple) ← child "value"
    if let .map key item := kind then
      return (item, .lookupKey tuple (← expect key (← child "slice")))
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
    let left ← child "left"
    if left.1 == .never then return left
    let operator ← decodeArithmetic (← json.getObjValAs? String "operator")
    binaryTerm operator left (← child "right")
  | "compare" =>
    let operators ← json.getObjValAs? (List String) "operators"
    let operands ← json.getObjValAs? (List Json) "comparators"
    unless operators.length == operands.length && !operators.isEmpty && operators.length <= 16 do
      throw "Unsupported comparison chain"
    let left ← child "left"
    if left.1 == .never then return left
    let rights ← decodeOperands context fuel operands
    let mut steps := []
    let mut lhs := left
    for (operator, rhs) in operators.zip rights do
      let relation ← decodeRelation operator
      if rhs.1 == .never then
        let failed := Term.sequence rhs.2 .unmodeled
        if steps.isEmpty then return (.never, .sequence left.2 failed)
        steps := (relation, failed) :: steps
        break
      let kind := lhs.1.underlying
      match relation with
      | .sameNone | .differentNone =>
        unless lhs.1 == .unit || rhs.1 == .unit do
          throw "Only identity comparisons with None are supported"
      | .equal | .notEqual =>
        let supported := kind.isScalar || (match kind with | .frozenSet _ => true | _ => false)
        unless kind == rhs.1.underlying && supported do throw "Unsupported equality operand type"
      | _ =>
        unless kind == rhs.1.underlying && [Kind.int, .sequence .text, .sequence .bytes].contains kind do
          throw "Unsupported ordering operand type"
      steps := (relation, rhs.2) :: steps
      lhs := rhs
    let slot := context.nextSlot
    return (.bool, .bind slot left.2 (compareChain (.slot slot) (slot + 1) steps.reverse))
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
    let yes ← child "then_value"
    let no ← child "else_value"
    let kind := if yes.1 == .never then no.1
      else if no.1 == .never then yes.1
      else if yes.1 == .unit then optionalKind no.1
      else if no.1 == .unit then optionalKind yes.1 else yes.1
    return (kind, .branch condition (← expect kind yes) (← expect kind no))
  | "call" =>
    let callee ← json.getObjVal? "callee"
    unless (← json.getObjValAs? (Array Json) "keywords").isEmpty do
      throw "Keyword arguments are unsupported"
    let args ← json.getObjValAs? (List Json) "arguments"
    unless args.length <= 16 do
      throw "Too many call arguments"
    if let .ok exception := exceptionClass 8 context callee then
      return (.exception, ← constructException context fuel exception args)
    let values ← decodeOperands context fuel args
    let failedArgument := eagerFailure values
    if let some name := (loadedName callee).toOption then
      if let some (kind, callback) := context.symbols.lookup name then
        match kind with
        | .pureCallable parameters returns | .effectCallable parameters returns _ =>
          if let some failure := failedArgument then return (.never, .sequence callback failure)
          unless parameters.length == values.length do throw "Expected every callback argument"
          let arguments ← (parameters.zip values).mapM fun (expected, value) => expect expected value
          return (returns, .invoke callback (tupleTerms arguments))
        | _ => throw "Unsupported local call target"
    if (kindOf callee).toOption == some "attribute" && values.isEmpty then
      let method ← callee.getObjValAs? String "name"
      if ["strip", "lower"].contains method then
        let receiver ← callee.getObjVal? "value"
        if let .ok (.sequence .text, receiver) := decodeTerm context fuel receiver then
          return (.sequence .text, .textMethod (if method == "strip" then .strip else .lower) receiver)
    let (importModule, name, binding) ← resolveTarget context callee
    if let some failure := failedArgument then
      match binding with
      | .function _ | .class _ | .registered | .builtinLen | .builtinSum | .builtinStr
      | .builtinPrint | .builtinOpen | .builtinFrozenSet | .builtinRange => return (.never, failure)
      | _ => pure ()
    if let .builtinPrint := binding then
      return (.unit, .externalCall (context.allowedExternal.contains "console") false [.os, .value] []
        false (tupleTerms (values.map Prod.snd)) .unit)
    if let .builtinOpen := binding then
      let some operation ← decodeApiCall context (some "io") "open" callee args values
        | throw "Unsupported builtin open arguments"
      return operation
    if let .registered := binding then
      let some operation ← decodeApiCall context none name callee args values
        | throw "Unsupported external call arguments"
      return operation
    if let .builtinLen := binding then
      let [(kind, value)] := values | throw "Expected one argument to len"
      match kind with
      | .tuple _ | .variadic _ | .sequence _ | .localList _ _ => return (.int, .length value)
      | _ => throw "Unsupported argument to len"
    if let .builtinStr := binding then
      let [(.exception, value)] := values | throw "Expected a caught exception"
      return (.sequence .text, .exceptionString value)
    if let .builtinSum := binding then
      let [(kind, value)] := values | throw "Expected one argument to sum"
      match kind with
      | .variadic .int | .localList _ .int => return (.int, .sum value)
      | .tuple members =>
        unless members.all (· == .int) do throw "Expected integer elements"
        return (.int, .sum value)
      | _ => throw "Unsupported argument to sum"
    if let .builtinFrozenSet := binding then
      let [(kind, value)] := values | throw "Expected one frozenset argument"
      let element ← match kind with
        | .variadic element => pure element
        | .tuple (first :: rest) => do
          unless rest.all (· == first) do throw "Expected matching frozenset element types"
          pure first
        | _ => throw "Expected a tuple for a frozenset"
      unless element.isScalar do throw "Unsupported frozenset element"
      return (.frozenSet element, .makeFrozenSet value)
    if let .builtinRange := binding then
      let integers ← values.mapM (expect .int)
      let program ← match integers with
        | [stop] => pure (Term.range (.integer 0) stop (.integer 1))
        | [start, stop] => pure (Term.range start stop (.integer 1))
        | [start, stop, step] => pure (Term.range start stop step)
        | _ => throw "Expected one to three range arguments"
      return (.range, program)
    if let some moduleName := importModule then
      if let some operation ← decodeApiCall context (some moduleName) name callee args values then
        return operation
    if importModule == some "efct" && !(context.sources.project.getObjVal? "efct").isOk then
      if ["Ok", "Err"].contains name then
        let [(kind, value)] := values | throw "Expected one Result payload"
        let success := name == "Ok"
        return (.resultVariant success kind, .result success value)
      if name == "FrozenMap" then
        let [(.tuple (.tuple [key, item] :: rest), entries)] := values
          | throw "Expected fixed map entries"
        unless key.isScalar && item.isScalar && rest.all (· == .tuple [key, item]) do
          throw "Unsupported FrozenMap entries"
        return (.map key item, .makeMap entries)
    let moduleName := importModule.getD context.moduleName
    let (items, definition) ← match importModule with
      | none => pure (context.items, some binding)
      | some moduleName => do
        let items ← moduleItems (← context.sources.project.getObjValAs? String moduleName)
        pure (items, ← globalBinding items context.sources name)
    let records ← if importModule.isNone then pure context.records
      else recordKinds moduleName items context.sources
    if let some (.class _) := definition then
      let some (.record recordModule name fields) := records.records.lookup name | throw "Expected a frozen record"
      if let some failure := failedArgument then return (.never, failure)
      unless values.length == fields.length do throw "Expected every record field explicitly"
      let arguments ← (values.zip fields).mapM fun (value, (_, kind)) => expect kind value
      return (.record recordModule name fields, tupleTerms arguments)
    let some (.function function) := definition | throw "Expected a unique project function"
    if let some failure := failedArgument then return (.never, failure)
    let key := (moduleName, name)
    let formals ← parameters records function
    unless values.length == formals.length do
      throw "Expected every argument explicitly"
    let arguments ← (values.zip formals).mapM fun (value, (_, kind)) => expect kind value
    let kind ← annotation records 8 (← function.getObjVal? "returns")
    if let some phase := context.recursiveGroup.lookup key then
      return (kind, .callRecursive kind (tupleTerms (.integer (Int.ofNat phase) :: arguments)))
    if context.recursive && context.activeFunctions.head? == some key then
      return (kind, .callRecursive kind (tupleTerms arguments))
    if context.activeFunctions.contains key || context.activeFunctions.length >= 5 then
      throw "Recursive or deeply nested call"
    let firstSlot := context.nextSlot + 16
    let calleeScope := { context with moduleName, items, records }
    if let .ok entry := recursionMember calleeScope name function then
      if let some program ← decodeMutual entry firstSlot arguments fuel then
        return (kind, program)
    let (body, ranking) ← decodeCallee context key items records function formals firstSlot kind fuel
    if let some (index, ascending) := ranking then
      return (kind, .recursion kind firstSlot formals.length index ascending 0 context.recursionPrefix (tupleTerms arguments)
        (encodeRecursiveResult kind body))
    let program := arguments.zipIdx.foldr (fun (arg, index) body =>
      Term.bind (firstSlot + index) arg body) body
    return (kind, program)
  | _ => throw "Unsupported AST expression"

private partial def decodeOperands (context : Context) (fuel : Nat) : List Json → Except String (List (Kind × Term))
  | [] => pure []
  | first :: rest => do
    let value ← decodeTerm context fuel first
    if value.1 == .never then return [value]
    return value :: (← decodeOperands context fuel rest)

private partial def decodeConstant (scope : Context) (fuel : Nat) (definition : Json) :
    Except String (Kind × Term) := do
  let expression ← definition.getObjVal? "value"
  unless literalConstant fuel expression do throw "Expected an immutable literal constant"
  let value ← decodeTerm scope fuel expression
  let kind ← annotation scope.records 8 (← definition.getObjVal? "annotation")
  return (kind, ← expect kind value)

private partial def decodeMutual (entry : RecursionMember) (firstSlot : Nat)
    (arguments : List Term) (fuel : Nat) : Except String (Option Term) := do
  let component := mutualComponent entry
  unless component.length > 1 && component.length <= 5 do return none
  let (index, ascending) := mutualRank component
  let ordered := orderPhases component index
  let group := ordered.zipIdx.map fun (member, phase) => (member.key, phase)
  let some initial := group.lookup entry.key | throw "Missing entry phase"
  let width := ordered.foldl (fun count member => max count member.formals.length) 0
  let bodies ← ordered.zipIdx.mapM fun (member, phase) => do
    let scope := { member.scope with
      symbols := slotSymbols member.formals (firstSlot + 1)
      nextSlot := firstSlot + width + 1
      activeFunctions := (group.map Prod.fst) ++ entry.scope.activeFunctions
      currentException := none
      recursive := false
      recursiveGroup := group }
    let body ← decodeBlock scope member.result fuel member.body (functionExit member.result)
    return (phase, encodeRecursiveResult member.result body)
  -- Only the generated entry and recursive calls can supply a phase. The
  -- default arm extends the step to arbitrary frames in the induction.
  let dispatch := bodies.foldr (fun (phase, body) rest =>
    .branch (.compare .equal (.slot firstSlot) (.integer (Int.ofNat phase))) body rest) (.integer 0)
  return some (.recursion entry.result firstSlot (width + 1) index ascending ordered.length entry.scope.recursionPrefix
    (tupleTerms (.integer (Int.ofNat initial) :: arguments)) dispatch)

private partial def decodeCallee (context : Context) (key : String × String)
    (items : List Json) (records : AnnotationBindings) (function : Json) (formals : List (String × Kind))
    (firstSlot : Nat) (kind : Kind) (fuel : Nat) :
    Except String (Term × Option (Nat × Bool)) := do
  let (moduleName, name) := key
  let body ← function.getObjValAs? (List Json) "body"
  let ranking := recursionRank name formals kind body
  let names ← localNames 32 body
  let callee := { context with
    moduleName := moduleName
    items := items
    records := records
    symbols := slotSymbols formals firstSlot
    localNames := formals.map Prod.fst ++ names
    nextSlot := firstSlot + 16
    activeFunctions := key :: context.activeFunctions
    currentException := none
    recursive := ranking.isSome
    recursiveGroup := []
  }
  return (← decodeBlock callee kind fuel body (functionExit kind), ranking)

private partial def constructException (context : Context) (fuel : Nat)
    (exception : ExceptionKind) (arguments : List Json) : Except String Term := do
  if let .group _ := exception then
    let [message, members] := arguments | throw "Expected an exception group message and members"
    let message ← expect (.sequence .text) (← decodeTerm context fuel message)
    unless ["list", "tuple"].contains (← kindOf members) do
      throw "Expected explicit exception group members"
    let entries ← members.getObjValAs? (List Json) "elements"
    unless !entries.isEmpty && entries.length <= 16 do
      throw "Expected a nonempty exception group"
    let values ← entries.mapM fun entry => do expect .exception (← decodeTerm context fuel entry)
    return .sequence message (.exceptionGroup (tupleTerms values))
  match arguments with
  | [] => return .exception (.withMessage exception [] false)
  | [message] =>
    let message ← expect (.sequence .text) (← decodeTerm context fuel message)
    return .describedException exception message
  | _ => throw "Unsupported exception arguments"

private partial def raisedValue (context : Context) (expression : Json) : Except String Term := do
  if expression == .null then
    if let some slot := context.currentException then return .slot slot
    -- A Python caller may already be handling an exception, even when this
    -- body has no locally known active exception.
    return .ambientException
  if let .ok exception := exceptionClass 8 context expression then
    return ← constructException context 32 exception []
  expect .exception (← decodeTerm context 32 expression)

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
      -- An unmodeled arm cannot finish successfully. A proof may still
      -- succeed when the condition makes that arm unreachable.
      return (decodeBlock context kind fuel (arm ++ rest) flow).toOption.getD .unmodeled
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
    let (valueKind, term) ← if statementKind == "assign" && (kindOf value).toOption == some "list" then do
      let elements ← value.getObjValAs? (List Json) "elements"
      let first :: rest := elements | throw "Expected a nonempty local list"
      unless elements.length <= 16 do throw "Local list literal is too large"
      let (element, first) ← decodeTerm context 32 first
      let rest ← rest.mapM (fun item => do expect element (← decodeTerm context 32 item))
      pure (.localList context.nextSlot element, tupleTerms (first :: rest))
    else decodeTerm context 32 value
    let (valueKind, term) ← match statementKind with
      | "annotated_assignment" => do
        let declared ← annotation context.records 8 (← statement.getObjVal? "annotation")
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
    let message ← statement.getObjVal? "message"
    let failure ← if message == .null then pure (Term.raiseException (.exception (.withMessage .assertion [] false)))
      else do
        let (kind, message) ← decodeTerm context 32 message
        if kind == .sequence .text then pure (Term.raiseException (.describedException .assertion message))
        else pure (.sequence message (.raiseException (.exception .assertion)))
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
      let assigned ← localNames 32 body
      let carryTarget := (loopContext.symbols.lookup target).map Prod.fst == some elementKind &&
        elementKind != .unit
      let carried ← carryLocals (if carryTarget then target :: assigned else assigned.filter (· != target))
        loopContext
      let owners ← carriedLists loopContext body (target :: assigned)
      let firstSlot := loopContext.nextSlot
      let bodyContext := (loopContext.withLoopSlots carried).withListSlots owners
      let elementSlot := bodyContext.nextSlot
      let iterationContext := { (bodyContext.bindLocal target elementKind) with
        loopListScope := some (firstSlot, owners) }
      -- An initially bound target keeps its old value when there are no items.
      -- Other targets can be unbound after an empty iterator.
      let afterLoop := { bodyContext with
        nextSlot := elementSlot + 1
        symbols := bodyContext.symbols.filter fun (name, _) => carryTarget || name != target }
      let finished ← exhausted afterLoop fuel
      if carried.bindings.isEmpty && owners.isEmpty && flow.onRaise.isNone then
        let complete : Continuation := fun _ _ => pure .unit
        let simple := decodeBlock iterationContext kind fuel body
          { next := complete
            onContinue := some complete
            onReturn := some fun _ _ _ => throw "An early return needs the loop continuation" }
        if let .ok iteration := simple then
          let iterations := Term.bind afterLoop.nextSlot (.forEach (.slot iterator) elementSlot iteration) finished
          return ← flow.bindAction context fuel value iterations
      let advance : Continuation := fun state _ => carryLoopState carried owners state
      let iteration ← decodeBlock iterationContext kind fuel body
        (flow.loopBody loopContext advance next)
      let iterations := Term.forFold (.slot iterator) (carried.layout firstSlot owners.length) elementSlot
        (← carryLoopState carried owners loopContext) iteration finished
      return ← flow.bindAction context fuel value iterations
    let condition ← statement.getObjVal? "condition"
    let literalTrue := (kindOf condition).toOption == some "constant" &&
      (condition.getObjVal? "value").toOption.any (fun value =>
        (kindOf value).toOption == some "bool" &&
        (value.getObjValAs? Bool "value").toOption == some true)
    if body.all (fun stmt => (kindOf stmt).toOption.any (["pass", "continue"].contains ·)) then
      if literalTrue then return .diverge
      -- Loading an exact local boolean has no side effects. A body with
      -- only pass/continue cannot change that value or leave the loop.
      if let .ok name := loadedName condition then
        if let some (.bool, test) := context.symbols.lookup name then
          return .branch test .diverge (← exhausted context fuel)
    if let some (name, ascending, boundary) := whileRanking 32 condition then
      let compiled := decodeRankedWhile context kind fuel body condition name ascending boundary
        flow next exhausted
      if let .ok program := compiled then return program
    decodeWhile context kind fuel body condition 3 flow next exhausted
  | "break" =>
    let some resume := flow.onBreak | throw "Expected an enclosing loop"
    resume context fuel
  | "continue" =>
    let some resume := flow.onContinue | throw "Expected an enclosing loop"
    resume context fuel
  | "match" =>
    let some (.importedModule "efct") ← globalBinding context.items context.sources "efct"
      | throw "Expected the Efct module binding"
    if context.localNames.contains "efct" || (context.sources.project.getObjVal? "efct").isOk then
      throw "The Efct Result classes are shadowed"
    let subject ← statement.getObjVal? "subject"
    let (.result success failure, scrutinee) ← decodeTerm context 32 subject
      | throw "Expected a Result subject"
    let [first, second] ← statement.getObjValAs? (List Json) "cases"
      | throw "Expected two exhaustive Result cases"
    let slot := context.nextSlot
    let compile := fun case => do
      let (isOk, binding) ← resultPattern case
      let payload := if isOk then success else failure
      let variant := Kind.resultVariant isOk payload
      let symbols := match (loadedName subject).toOption with
        | some name => (name, variant, .slot slot) :: context.symbols
        | none => context.symbols
      let selected := { context with nextSlot := slot + 1, symbols }
      let statements := (← case.getObjValAs? (List Json) "body") ++ rest
      let body ← match binding with
        | some name => do
          let body ← decodeBlock (selected.bindLocal name payload) kind fuel statements flow
          pure (Term.bind selected.nextSlot (.resultPayload isOk (.slot slot)) body)
        | none => decodeBlock selected kind fuel statements flow
      return (isOk, body)
    let (firstOk, firstBody) ← compile first
    let (secondOk, secondBody) ← compile second
    unless firstOk != secondOk do throw "Expected both Result variants"
    let branch := if firstOk then Term.branch (.resultIsOk (.slot slot)) firstBody secondBody
      else Term.branch (.resultIsOk (.slot slot)) secondBody firstBody
    flow.bindAction context fuel scrutinee branch
  | "with" =>
    let managers ← statement.getObjValAs? (List Json) "items"
    let body ← statement.getObjValAs? (List Json) "body"
    decodeWith context kind fuel managers body { flow with next }
  | "try" | "try_star" =>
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
        some fun state fuel slot =>
          if statementKind == "try_star" then decodeGroupHandlers state kind fuel handlers exit slot []
          else decodeHandlers state kind fuel handlers exit slot
    }
    decodeBlock context kind fuel body bodyFlow
  | "raise" =>
    let value ← raisedValue context (← statement.getObjVal? "exception")
    let cause ← statement.getObjVal? "cause"
    let action ← if cause == .null then pure (Term.raiseException value)
      else do
        let cause := match decodeTerm context 32 cause with
          | .ok (.unit, term) | .ok (.never, term) | .ok (.optional .exception, term) => term
          | _ => (raisedValue context cause).toOption.getD .unmodeled
        -- The cause expression is evaluated after the exception expression.
        -- Its value does not change the class matched by a handler.
        let slot := context.nextSlot
        pure (.bind slot value (.sequence cause (.raiseException (.slot slot))))
    if flow.onRaise.isNone then return action
    flow.bindAction context fuel action .fallthrough
  | "expression" =>
    let value ← statement.getObjVal? "value"
    let appendTarget := do
      guard ((kindOf value).toOption == some "call")
      let target ← (value.getObjVal? "callee").toOption
      guard ((kindOf target).toOption == some "attribute")
      guard ((target.getObjValAs? String "name").toOption == some "append")
      (target.getObjVal? "value").toOption >>= fun receiver => (loadedName receiver).toOption
    if let some target := appendTarget then
      let some (.localList identity element, list) := context.symbols.lookup target
        | throw "Expected a local list receiver"
      unless context.canMutateList identity && (← value.getObjValAs? (List Json) "keywords").isEmpty do
        throw "Unsupported local list mutation"
      let [argument] ← value.getObjValAs? (List Json) "arguments" | throw "Expected one append argument"
      let item ← expect element (← decodeTerm context 32 argument)
      let slot := context.nextSlot
      let symbols := context.symbols.map fun (name, kind, term) =>
        match kind with
        | .localList owner _ =>
          (name, kind, if owner == identity then .slot slot else term)
        | _ => (name, kind, term)
      let updated := { context with nextSlot := slot + 1, symbols }
      return ← flow.bindAction context fuel (.append list item) (← next updated fuel)
    let isPrint := (kindOf value).toOption == some "call"
      && ((value.getObjVal? "callee").bind loadedName).toOption == some "print"
    if isPrint && !context.allowedExternal.contains "console" then
      -- Keep unsupported arguments in unreachable print statements opaque.
      return .externalCall false false [] [] false .unit .unit
    let (_, first) ← decodeTerm context 32 value
    if flow.onRaise.isNone then return .sequence first (← next context fuel)
    flow.bindAction context fuel first (← next { context with nextSlot := context.nextSlot + 1 } fuel)
  | "pass" => next context fuel
  | _ => throw "Unsupported AST statement"

private partial def decodeWith (context : Context) (kind : Kind) (fuel : Nat)
    (managers body : List Json) (flow : Flow) : Except String Term := do
  let manager :: remaining := managers | return ← decodeBlock context kind fuel body flow
  let fuel + 1 := fuel | throw "Too many context managers"
  let (arguments, target) ← suppressionArguments context manager
  let mut selectors := []
  for argument in arguments do
    if let .ok selector := exceptionClass 8 context argument then
      selectors := selector :: selectors
    else
      -- Earlier managers are active during this argument evaluation. This
      -- manager does not protect its own arguments or bind its target yet.
      let operand ← expect .never (← decodeTerm context 32 argument)
      return ← flow.bindAction context fuel operand .unmodeled
  let suppress := fun state fuel slot => do
    let residualSlot := state.nextSlot
    let state := { state with nextSlot := residualSlot + 1 }
    return Term.suppress slot residualSlot selectors.reverse (← flow.next state fuel)
      (← flow.propagate state fuel residualSlot)
  let managed := { flow with onRaise := some suppress }
  if let some target := target then
    let program ← decodeWith (context.bindLocal target .unit) kind fuel remaining body managed
    return .bind context.nextSlot .unit program
  decodeWith context kind fuel remaining body managed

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

private partial def decodeRankedWhile (context : Context) (kind : Kind) (fuel : Nat)
    (body : List Json) (condition : Json) (name : String) (ascending : Bool) (boundary : Int)
    (flow : Flow) (onBreak exhausted : Continuation) : Except String Term := do
  let assigned ← localNames 32 body
  let carried ← carryLocals (name :: assigned) context
  let some (_, index) := carried.integers.zipIdx.find? (fun (candidate, _) => name == candidate)
    | throw "The loop condition needs a bound ranking variable"
  let owners ← carriedLists context body assigned
  let initial ← carryLoopState carried owners context
  let stepContext := (context.withLoopSlots carried).withListSlots owners
  let test ← expect .bool (← decodeTerm stepContext 32 condition)
  let advance : Continuation := fun state _ => carryLoopState carried owners state
  let stepFlow := flow.loopBody context advance onBreak
  let test ← if stepFlow.onRaise.isNone then pure test else
    stepFlow.bindAction stepContext fuel test (.slot stepContext.nextSlot)
  let iteration ← decodeBlock { stepContext with loopListScope := some (context.nextSlot, owners) }
    kind fuel body stepFlow
  let next ← exhausted stepContext fuel
  return .whileFold (carried.layout context.nextSlot owners.length) index ascending boundary
    initial test iteration next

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

private partial def decodeGroupHandlers (context : Context) (kind : Kind) (fuel : Nat)
    (handlers : List Json) (exit : Flow) (residualSlot : Nat) (pending : List Nat) :
    Except String Term := do
  let handler :: rest := handlers | do
    let mergedSlot := context.nextSlot
    let context := { context with nextSlot := mergedSlot + 1 }
    return .mergeGroup residualSlot mergedSlot pending (← exit.next context fuel)
      (← exit.propagate context fuel mergedSlot)
  let fuel + 1 := fuel | throw "Too many exception group handlers"
  let selectors ← exceptionSelectors context handler
  unless selectors.all (fun selector => match selector with | .group _ => false | _ => true) do
    throw "An except* handler must select leaf exception types"
  let binding ← if (← kindOf handler) == "typed_binding" then
    pure (some (← handler.getObjValAs? String "binding"))
    else pure none
  let matchedSlot := context.nextSlot
  let restSlot := matchedSlot + 1
  let handlerContext := { context with
    nextSlot := restSlot + 1
    currentException := some matchedSlot
    symbols := match binding with
      | some name => (name, (.exception, .slot matchedSlot)) :: context.symbols
      | none => context.symbols }
  let leave := fun state => { state with
    currentException := context.currentException
    symbols := state.symbols.filter fun (name, _) => some name != binding }
  let flow : Flow := {
    next := fun state fuel => decodeGroupHandlers state kind fuel rest exit restSlot pending
    onReturn := some fun _ _ _ => throw "Return from an except* handler is unsupported"
    onRaise := some fun state fuel slot =>
      decodeGroupHandlers state kind fuel rest exit restSlot (slot :: pending)
  }
  let recovery ← decodeBlock handlerContext kind fuel
    (← handler.getObjValAs? (List Json) "body") (flow.afterContext leave)
  return .splitGroup residualSlot matchedSlot restSlot selectors recovery
    (← decodeGroupHandlers context kind fuel rest exit residualSlot pending)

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
-- Use the prefix visible at each top-level expression. Declarations accepted
-- here are inert in the EFCT module model; their bindings become visible
-- after definition. An imported initializer can instead already be cached.
private partial def decodeInitializer (context : Context) (items : List Json)
    (active : List String) (fuel : Nat) : Except String Term := do
  let fuel + 1 := fuel | throw "Module initialization is too deep"
  let mut priorItems := []
  let mut actions := []
  for item in items do
    let visible := priorItems.reverse
    let records ← recordKinds context.moduleName visible context.sources
    let scope := { context with items := visible, records }
    match ← kindOf item with
    | "statement" =>
      let statement ← item.getObjVal? "statement"
      match ← kindOf statement with
      | "assign" =>
        unless (← assignmentName statement) == "_efct" do throw "Unexpected module assignment"
        priorItems := item :: priorItems
      | "expression" =>
        actions := (← decodeBlock scope .unit 32 [statement] (functionExit .unit)) :: actions
      | "pass" => pure ()
      | _ => throw "Unsupported module initializer statement"
    | "annotated_assignment" =>
      let _ ← decodeConstant scope 32 item
      priorItems := item :: priorItems
    | "function" =>
      let arguments ← item.getObjVal? "parameters"
      unless (← arguments.getObjValAs? (List Json) "defaults").isEmpty &&
          (← arguments.getObjValAs? (List Json) "keyword_defaults").all (· == .null) do
        throw "A default expression is evaluated during module initialization"
      let _ ← parameters scope.records item
      let _ ← annotation scope.records 8 (← item.getObjVal? "returns")
      priorItems := item :: priorItems
    | "class" =>
      let _ ← globalBinding (scope.items ++ [item]) context.sources
        (← item.getObjValAs? String "name")
      priorItems := item :: priorItems
    | "import" | "import_from" =>
      let fromImport := (← kindOf item) == "import_from"
      if fromImport then
        unless (← item.getObjValAs? Nat "level") == 0 do throw "Relative module initialization import"
      for binding in ← item.getObjValAs? (List Json) "names" do
        let name ← binding.getObjValAs? String "name"
        unless name != "*" do throw "Star module initialization import"
        let moduleName ← if fromImport then item.getObjValAs? String "module" else pure name
        let mut path := ""
        for part in moduleName.splitOn "." do
          path := if path.isEmpty then part else path ++ "." ++ part
          if modeledModules.contains path then
            unless !(context.sources.project.getObjVal? path).isOk do
              throw "A modeled system module is shadowed"
            continue
          if active.contains path then throw "Cyclic module initialization"
          let items ← moduleItems (← context.sources.project.getObjValAs? String path)
          let records ← recordKinds path items context.sources
          let imported := { context with
            moduleName := path, items, records, symbols := [], localNames := [], nextSlot := 16 }
          let initializer ← decodeInitializer imported items (path :: active) fuel
          actions := Term.importModule initializer :: actions
      priorItems := item :: priorItems
    | _ => throw "Unsupported module initializer item"
  return actions.foldl (fun next action => .sequence action next) .unit

end

private def decodeProgram (payload : String) : Except String Term := do
  let request ← Json.parse payload
  unless (← request.getObjValAs? Nat "version") == 18 do
    throw "Unknown AST proof protocol"
  let span ← request.getObjVal? "function_span"
  let moduleName ← request.getObjValAs? String "module"
  let projectSources ← request.getObjVal? "project_sources"
  let ast ← match ← request.getObjValAs? (Option String) "ast" with
    | some ast => pure ast
    | none => projectSources.getObjValAs? String moduleName
  let items ← moduleItems ast
  let sources : ModuleSources := {
    project := projectSources
    registeredSymbols := ← request.getObjValAs? (List String) "registered_symbols"
  }
  let records ← recordKinds moduleName items sources
  let allowDivergence ← request.getObjValAs? Bool "allow_divergence"
  let recursionPrefix ← request.getObjValAs? Bool "recursion_prefix"
  if recursionPrefix && !allowDivergence then throw "A finite prefix requires divergence permission"
  let effectVariables ← request.getObjValAs? (List String) "allowed_effect_variables"
  let context : Context := {
    moduleName
    items
    sources
    records
    symbols := []
    localNames := []
    nextSlot := 16
    activeFunctions := []
    recursionPrefix
    builtinLen := ← request.getObjValAs? Bool "builtin_len"
    builtinSum := ← request.getObjValAs? Bool "builtin_sum"
    builtinStr := ← request.getObjValAs? Bool "builtin_str"
    builtinPrint := ← request.getObjValAs? Bool "builtin_print"
    allowedExternal := ← request.getObjValAs? (List String) "allowed_external"
    apiOperations := ← request.getObjValAs? (List Json) "api_operations"
    registeredOperations := ← request.getObjValAs? (List Json) "registered_operations"
    builtinFrozenSet := ← request.getObjValAs? Bool "builtin_frozen_set"
    builtinRange := ← request.getObjValAs? Bool "builtin_range"
    builtinExceptions := ← request.getObjValAs? Bool "builtin_exceptions"
  }
  let program ← if ← request.getObjValAs? Bool "module_initializer" then do
    unless effectVariables.isEmpty do throw "A module initializer has no effect variables"
    unless items.any (fun item => moduleContractSpan item == some span) do
      throw "Expected the source module contract"
    decodeInitializer context items [moduleName] 16
  else do
    let functions := items.filter fun item =>
      (kindOf item).toOption == some "function" && (item.getObjVal? "span").toOption == some span
    let [function] := functions | throw "Expected a unique source function"
    let typeParameters ← function.getObjValAs? (List Json) "type_parameters"
    unless effectVariables.all (fun name => typeParameters.any (fun parameter =>
        (kindOf parameter).toOption == some "type_variable" &&
        (parameter.getObjValAs? String "name").toOption == some name)) do
      throw "Expected effect variables declared by this function"
    let formals ← parameters records function
    let name ← function.getObjValAs? String "name"
    let build : StateM Nat Symbols := formals.mapM fun (parameter, kind) => do
      return (parameter, (kind, ← symbolicValue 40 kind effectVariables))
    let (symbols, _) := build.run 0
    let body ← function.getObjValAs? (List Json) "body"
    let names ← localNames 32 body
    let kind ← annotation records 8 (← function.getObjVal? "returns")
    let ranking := recursionRank name formals kind body
    let arguments := symbols.map fun (_, _, term) => term
    let mutualProgram ← match recursionMember context name function with
      | .ok entry => decodeMutual entry 16 arguments 32
      | .error _ => pure none
    match mutualProgram with
    | some program => pure program
    | none =>
      let scope := { context with
        symbols := if ranking.isSome then slotSymbols formals 0 else symbols
        localNames := formals.map Prod.fst ++ names
        activeFunctions := [(moduleName, name)]
        recursive := ranking.isSome }
      let body ← decodeBlock scope kind 32 body (functionExit kind)
      match ranking with
      | some (index, ascending) =>
        pure (.recursion kind 0 formals.length index ascending 0 context.recursionPrefix (tupleTerms arguments)
          (encodeRecursiveResult kind body))
      | none => pure body
  let ordinary ← request.getObjValAs? (List String) "allowed_raises"
  let groups ← request.getObjValAs? (List String) "allowed_group_leaves"
  let program ← if ordinary.isEmpty && groups.isEmpty && effectVariables.isEmpty then pure program else
    pure (.allowRaises (← ordinary.mapM (contractException context))
      (← groups.mapM (contractException context)) effectVariables program)
  if allowDivergence || !effectVariables.isEmpty then return .allowDivergence allowDivergence effectVariables program
  return program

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
