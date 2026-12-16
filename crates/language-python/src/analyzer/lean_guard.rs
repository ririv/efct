//! Kernel-checked Python function and module contracts from the CPython AST.
mod compiler;
mod protocol;

use protocol::{
    AST_VERSION, AstApiOperation, AstObligation, Request, ast_api_operations,
    ast_registered_operation,
};

use std::cell::Cell;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use efct_model::{Effect, EffectFormula, EffectTerm, PartialBehavior};
use efct_protocol::TrustPolicy;

use crate::external::{ExternalDefinition, policy_rejects};
use crate::hir::{Function, FunctionKind};

const MAX_ANALYSIS_PROOF_TIME: Duration = Duration::from_secs(120);

#[derive(PartialEq)]
pub(super) enum ProofError {
    MissingAst,
    BudgetExhausted,
    Unproved,
}

impl ProofError {
    pub(super) fn message(self) -> &'static str {
        match self {
            Self::MissingAst => "The CPython AST is unavailable to Lean",
            Self::BudgetExhausted => "Lean exhausted the Python proof time budget",
            Self::Unproved => "Lean did not produce a checked proof of the Python body contract",
        }
    }
}

pub(super) struct Verifier<'a> {
    bin: &'a str,
    compiler: compiler::AstCompiler,
    elapsed: Cell<Duration>,
    source_modules: Option<&'a BTreeMap<&'a str, &'a str>>,
    externals: &'a BTreeMap<String, ExternalDefinition>,
    registered_operations: Vec<AstApiOperation<'a>>,
}

impl<'a> Verifier<'a> {
    pub(super) fn new(
        bin: &'a str,
        externals: &'a BTreeMap<String, ExternalDefinition>,
        policy: TrustPolicy,
        source_modules: Option<&'a BTreeMap<&'a str, &'a str>>,
        project_modules: &[&str],
    ) -> Self {
        let registered_operations = externals
            .values()
            .filter(|definition| !policy_rejects(policy, &definition.trust))
            .filter(|definition| {
                // The project may contain a source module absent from the AST snapshot.
                !project_modules.iter().any(|module| {
                    definition
                        .path
                        .strip_prefix(module)
                        .is_some_and(|suffix| suffix.starts_with('.'))
                })
            })
            .filter_map(ast_registered_operation)
            .collect();
        Self {
            bin,
            compiler: compiler::AstCompiler::default(),
            elapsed: Cell::new(Duration::ZERO),
            source_modules,
            externals,
            registered_operations,
        }
    }

    pub(super) fn verify(
        &self,
        function: &Function,
        bound: &EffectFormula,
    ) -> Result<(), ProofError> {
        let ast = function
            .source_ast
            .as_deref()
            .ok_or(ProofError::MissingAst)?;
        let mut ordinary = Vec::new();
        let mut group_leaves = Vec::new();
        let mut external = Vec::new();
        let mut effect_variables = Vec::new();
        for term in bound.iter() {
            match term {
                EffectTerm::Concrete(Effect::External(effect)) => external.push(effect.as_str()),
                EffectTerm::Concrete(Effect::Partial(PartialBehavior::Raise(exception))) => {
                    ordinary.push(exception.as_str());
                }
                EffectTerm::Concrete(Effect::Partial(PartialBehavior::RaiseGroup(exception))) => {
                    group_leaves.push(exception.as_str());
                }
                EffectTerm::Variable(variable) if variable.scope == function.name => {
                    effect_variables.push(variable.name.as_str());
                }
                _ => {}
            }
        }
        let module = function
            .name
            .rsplit_once('.')
            .map_or("__single__", |(module, _)| module);
        let mut obligation = AstObligation {
            version: AST_VERSION,
            function_span: function.span,
            module_initializer: function.kind == FunctionKind::ModuleInitializer,
            module,
            ast: (!self
                .source_modules
                .is_some_and(|sources| sources.get(module) == Some(&ast)))
            .then_some(ast),
            project_sources: self.source_modules,
            builtin_len: !self.externals.contains_key("len"),
            builtin_sum: !self.externals.contains_key("sum"),
            builtin_str: !self.externals.contains_key("str"),
            builtin_print: !self.externals.contains_key("print"),
            allowed_external: &external,
            allowed_effect_variables: &effect_variables,
            allow_divergence: bound.contains_divergence(),
            recursion_prefix: false,
            builtin_frozen_set: !self.externals.contains_key("frozenset"),
            builtin_range: !self.externals.contains_key("range"),
            builtin_exceptions: !self
                .externals
                .keys()
                .any(|path| crate::exceptions::resolve_builtin_exception(path).is_some()),
            allowed_raises: &ordinary,
            allowed_group_leaves: &group_leaves,
            registered_symbols: &self
                .externals
                .keys()
                .map(String::as_str)
                .collect::<Vec<_>>(),
            api_operations: ast_api_operations(),
            registered_operations: &self.registered_operations,
        };
        let ranked = self.check_obligation(&obligation);
        if ranked == Err(ProofError::Unproved) && obligation.allow_divergence {
            obligation.recursion_prefix = true;
            return self.check_obligation(&obligation);
        }
        ranked
    }

    fn check_obligation(&self, obligation: &AstObligation<'_>) -> Result<(), ProofError> {
        let request = Request::new(obligation).ok_or(ProofError::Unproved)?;
        let elapsed = self.elapsed.get();
        let remaining = MAX_ANALYSIS_PROOF_TIME.saturating_sub(elapsed);
        if remaining.is_zero() {
            return Err(ProofError::BudgetExhausted);
        }
        let started = Instant::now();
        let result = self
            .compiler
            .check(self.bin, &request, remaining)
            .ok_or(ProofError::Unproved);
        self.elapsed.set(elapsed.saturating_add(started.elapsed()));
        result
    }
}
