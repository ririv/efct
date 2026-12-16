//! Kernel-checked Python function and module contracts from the CPython AST.
mod compiler;
mod protocol;

use protocol::{
    AST_VERSION, AstApiOperation, AstObligation, Request, ast_api_operations,
    ast_registered_operation,
};

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::time::{Duration, Instant};

use crate::EXPERIMENTAL_LEAN_BIN as LEAN_BIN;
use efct_model::{Effect, EffectFormula, EffectTerm, PartialBehavior};
use efct_protocol::TrustPolicy;

use crate::external::{ExternalDefinition, policy_rejects};
use crate::hir::{Function, FunctionDeclaration, FunctionKind};

use super::FunctionSignature;

const MAX_AST_PROOFS: usize = 16;
const MAX_MODULE_AST_TIME: Duration = Duration::from_secs(48);
#[derive(Default)]
pub(super) struct ProofCache<'a> {
    ast_compiler: compiler::AstCompiler,
    ast_outcomes: RefCell<BTreeMap<String, bool>>,
    ast_elapsed: Cell<Duration>,
    registered_operations: Vec<AstApiOperation<'a>>,
    // Shared by all effect-refinement passes for the same source snapshot.
    verified_total: RefCell<BTreeSet<String>>,
}

impl<'a> ProofCache<'a> {
    pub(super) fn new(
        externals: &'a BTreeMap<String, ExternalDefinition>,
        policy: TrustPolicy,
        project_modules: &[&str],
    ) -> Self {
        let mut cache = Self::default();
        if LEAN_BIN.is_some() {
            cache.registered_operations = externals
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
        }
        cache
    }

    fn check_ast(&self, obligation: &AstObligation<'_>) -> bool {
        let Some(bin) = LEAN_BIN else {
            return false;
        };
        let Some(request) = Request::new(obligation) else {
            return false;
        };
        let mut cache = self.ast_outcomes.borrow_mut();
        if let Some(&result) = cache.get(&request.sha256) {
            return result;
        }
        let elapsed = self.ast_elapsed.get();
        if cache.len() >= MAX_AST_PROOFS || elapsed >= MAX_MODULE_AST_TIME {
            return false;
        }
        let started = Instant::now();
        let proved = self
            .ast_compiler
            .check(bin, &request, MAX_MODULE_AST_TIME - elapsed)
            .is_some();
        self.ast_elapsed
            .set(elapsed.saturating_add(started.elapsed()));
        cache.insert(request.sha256, proved);
        proved
    }
}

pub(super) struct ProofContext<'a> {
    cache: &'a ProofCache<'a>,
    function: &'a Function,
    externals: &'a BTreeMap<String, ExternalDefinition>,
    ast: Option<&'a str>,
    source_modules: Option<&'a BTreeMap<&'a str, &'a str>>,
    ast_totality: Cell<Option<bool>>,
    builtin_len: bool,
    builtin_sum: bool,
    builtin_str: bool,
    builtin_print: bool,
    builtin_frozen_set: bool,
    builtin_range: bool,
    builtin_exceptions: bool,
}

impl<'a> ProofContext<'a> {
    pub(super) fn new(
        cache: &'a ProofCache<'a>,
        function: &'a Function,
        signature: &FunctionSignature,
        source_modules: Option<&'a BTreeMap<&'a str, &'a str>>,
        externals: &'a BTreeMap<String, ExternalDefinition>,
    ) -> Self {
        let ast = function.source_ast.as_deref().filter(|_| {
            LEAN_BIN.is_some()
                && (function.declaration.is_pure()
                    || matches!(
                        signature.declaration,
                        FunctionDeclaration::BoundedEffects(_)
                    ))
        });
        Self {
            cache,
            function,
            externals,
            ast,
            source_modules,
            ast_totality: Cell::new(None),
            builtin_len: !externals.contains_key("len"),
            builtin_sum: !externals.contains_key("sum"),
            builtin_str: !externals.contains_key("str"),
            builtin_print: !externals.contains_key("print"),
            builtin_frozen_set: !externals.contains_key("frozenset"),
            builtin_range: !externals.contains_key("range"),
            builtin_exceptions: !externals
                .keys()
                .any(|path| crate::exceptions::resolve_builtin_exception(path).is_some()),
        }
    }

    pub(super) fn totality_verified(&self) -> bool {
        self.cache
            .verified_total
            .borrow()
            .contains(&self.function.name)
    }

    pub(super) fn ast_proves_totality(&self) -> bool {
        if self.totality_verified() {
            return true;
        }
        if let Some(total) = self.ast_totality.get() {
            return total;
        }
        let total = self.ast_proves_effects(&[], &[], &[], false);
        if total {
            self.cache
                .verified_total
                .borrow_mut()
                .insert(self.function.name.clone());
        }
        self.ast_totality.set(Some(total));
        total
    }

    pub(super) fn ast_proves_contract(&self, declared: &EffectFormula) -> bool {
        let mut ordinary = Vec::new();
        let mut group_leaves = Vec::new();
        let mut external = Vec::new();
        for term in declared.iter() {
            if let EffectTerm::Concrete(Effect::External(effect)) = term {
                external.push(effect.as_str());
                continue;
            }
            let (allowed, exception) = match term {
                EffectTerm::Concrete(Effect::Partial(PartialBehavior::Raise(exception))) => {
                    (&mut ordinary, exception)
                }
                EffectTerm::Concrete(Effect::Partial(PartialBehavior::RaiseGroup(exception))) => {
                    (&mut group_leaves, exception)
                }
                _ => continue,
            };
            allowed.push(exception.as_str());
        }
        let allow_divergence = declared.contains_divergence();
        (allow_divergence
            || !external.is_empty()
            || !ordinary.is_empty()
            || !group_leaves.is_empty())
            && self.ast_proves_effects(&ordinary, &group_leaves, &external, allow_divergence)
    }

    fn ast_proves_effects(
        &self,
        allowed_raises: &[&str],
        allowed_group_leaves: &[&str],
        allowed_external: &[&str],
        allow_divergence: bool,
    ) -> bool {
        let Some(ast) = self.ast else {
            return false;
        };
        let module = self
            .function
            .name
            .rsplit_once('.')
            .map_or("__single__", |(module, _)| module);
        self.cache.check_ast(&AstObligation {
            version: AST_VERSION,
            function_span: self.function.span,
            module_initializer: self.function.kind == FunctionKind::ModuleInitializer,
            module,
            ast: (!self
                .source_modules
                .is_some_and(|sources| sources.get(module) == Some(&ast)))
            .then_some(ast),
            project_sources: self.source_modules,
            builtin_len: self.builtin_len,
            builtin_sum: self.builtin_sum,
            builtin_str: self.builtin_str,
            builtin_print: self.builtin_print,
            allowed_external,
            allow_divergence,
            builtin_frozen_set: self.builtin_frozen_set,
            builtin_range: self.builtin_range,
            builtin_exceptions: self.builtin_exceptions,
            allowed_raises,
            allowed_group_leaves,
            registered_symbols: &self
                .externals
                .keys()
                .map(String::as_str)
                .collect::<Vec<_>>(),
            api_operations: ast_api_operations(),
            registered_operations: &self.cache.registered_operations,
        })
    }
}
