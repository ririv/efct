attribute [efct_ast_simps]
  EfctAst.Term.eval EfctAst.Arithmetic.eval EfctAst.Relation.eval EfctAst.bindIf EfctAst.bindOk
  EfctAst.bindAssoc EfctAst.bindError EfctAst.completedIf EfctAst.completedOk EfctAst.completedError EfctAst.attemptIf
  EfctAst.attemptOk EfctAst.attemptRaised EfctAst.attemptDiverged EfctAst.attemptCallbackDiverged
  EfctAst.permitDivergenceIf EfctAst.permitDiverged EfctAst.permitCallbackDiverged
  EfctAst.Eval.prefixOracle EfctAst.prefixSafeIf EfctAst.prefixSafeOk EfctAst.prefixSafeDiverged
  EfctAst.Eval.raisingPrefixOracle EfctAst.prefixAllowsIf EfctAst.prefixAllowsOk
  EfctAst.prefixAllowsDiverged EfctAst.prefixAllowsRaised EfctAst.permitDivergenceOk EfctAst.externalResult EfctAst.Value.invoke
  EfctAst.ExceptionKind.selectorName EfctAst.ExceptionKind.hasForeignGroup EfctAst.externalGroup
  EfctAst.Value.appendItem EfctAst.intLists
  EfctAst.readLoopState EfctAst.readLoopStep EfctAst.testLoop EfctAst.loopLocals EfctAst.argumentLocals
  EfctAst.CallbackData.toValue EfctAst.Value.asCallbackData EfctAst.Eval.mapM List.map_cons List.map_nil
  EfctAst.Value.textMethod EfctAst.Value.exceptionString EfctAst.ExceptionKind.keyRepr
  EfctAst.Value.asInt EfctAst.Value.asBool EfctAst.Value.asUnits EfctAst.Value.isNone EfctAst.Value.unwrap
  EfctAst.Value.resultIsOk EfctAst.Value.resultPayload EfctAst.Value.asKey EfctAst.Value.freeze
  EfctAst.keysOf EfctAst.sameMembers EfctAst.Value.lookupKey EfctAst.lookupEntry EfctAst.buildMap
  EfctAst.Key.integer.injEq EfctAst.Key.text.injEq EfctAst.Key.bytes.injEq List.reverse_cons
  List.reverse_nil eq_self EfctAst.Value.length EfctAst.Value.sum EfctAst.sumValues
  EfctAst.Value.concatenate EfctAst.Value.iterationCount EfctAst.Value.iterationElement
  EfctAst.makeRange EfctAst.Relation.compareValues EfctAst.Relation.ordered EfctAst.compareUnits
  EfctAst.Value.asTuple EfctAst.Value.subscript EfctAst.Value.atOffset EfctAst.Value.atPosition
  EfctAst.signedOffset EfctAst.Value.tupleElement EfctAst.integers EfctAst.recursiveLocals
  EfctAst.Eval.callBelow EfctAst.recursionMeasure EfctAst.recursiveResult EfctAst.rank List.getElem?_cons_zero
  List.getElem?_cons_succ Option.getD_some EfctAst.extend List.length_cons List.length_nil
  List.length_append List.cons_append List.nil_append Int.natCast_add Int.ofNat_zero
  Int.ofNat_eq_natCast Int.toNat_natCast Int.sub_zero Int.zero_sub Int.mul_one Int.zero_add
  Int.add_zero Nat.succ.injEq Nat.succ_ne_zero Bool.false_eq_true Bool.true_and Bool.false_and
  Bool.not_true Bool.not_false decide_true decide_false if_true if_false ite_self List.any_cons List.any_nil
  Bool.true_or Bool.false_or Bool.or_true Bool.or_false Bool.and_true Bool.and_false
  EfctAst.ExceptionKind.matches EfctAst.ExceptionKind.allowed List.all_cons List.all_nil
  EfctAst.ExceptionKind.partition EfctAst.ExceptionKind.suppress EfctAst.ExceptionKind.merge
  EfctAst.ExceptionKind.leaves EfctAst.ExceptionKind.nonemptyGroup EfctAst.Value.asException
  EfctAst.Value.optionalException EfctAst.Value.fromException EfctAst.exceptionLeaves
  EfctAst.loadExceptions Option.toList EfctAst.sameExceptionName Prod.fst List.flatMap_cons
  List.flatMap_nil List.filter_cons List.filter_nil Prod.snd decide_eq_true_eq
