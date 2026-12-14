
open Lean in
run_cmd do
  let .thmInfo theoremInfo ← getConstInfo `efct_guard
    | throwError "Expected a kernel-checked theorem"
  unless theoremInfo.type.isConstOf ``efct_expected do
    throwError "Unexpected proof obligation"
  let axioms ← collectAxioms `efct_guard
  unless axioms.all (fun name => name == ``propext || name == ``Quot.sound) do
    throwError "Unapproved axioms: {axioms}"
  let head := theoremInfo.value.getAppFn
  if head.isConstOf ``Or.inl then
    IO.println "efct-lean-v1:true"
  else if head.isConstOf ``Or.inr then
    IO.println "efct-lean-v1:false"
  else
    throwError "Unexpected proof constructor"
