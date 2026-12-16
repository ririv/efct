//! Proof obligations over immutable, exact Python integer parameters.
mod compiler;
mod protocol;

pub(super) use protocol::Predicate;
use protocol::{
    AST_VERSION, Arithmetic, Assumption, AstApiOperation, AstObligation, CheckedReply, Goal,
    Integer, Obligation, Outcome, Relation, Request, VERSION, ast_api_operations,
    ast_registered_operation,
};

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::time::{Duration, Instant};

use efct_protocol::{
    BinaryOperator, BooleanOperator, ComparisonOperator, ConstantValue, TrustPolicy, UnaryOperator,
};

use crate::EXPERIMENTAL_LEAN_BIN as LEAN_BIN;
use efct_model::{Effect, EffectFormula, EffectTerm, PartialBehavior};

use crate::external::{ExternalDefinition, policy_rejects};
use crate::hir::{Expression, Function, FunctionDeclaration, FunctionKind, Statement};
use crate::types::Type;

use super::FunctionSignature;
use super::typing::{StaticBoolean, statements_bind_name};

const MAX_PROOFS: usize = 32;
const MAX_MODULE_PROOF_TIME: Duration = Duration::from_secs(12);
const MAX_AST_PROOFS: usize = 16;
const MAX_MODULE_AST_TIME: Duration = Duration::from_secs(48);
const MAX_ASSUMPTIONS: usize = 8;
const MAX_TERM_DEPTH: usize = 12;
const MAX_TERM_NODES: usize = 64;

#[derive(Default)]
pub(super) struct ProofCache<'a> {
    outcomes: RefCell<BTreeMap<String, Option<CheckedReply>>>,
    elapsed: Cell<Duration>,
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

    fn check(&self, obligation: &Obligation<'_>) -> StaticBoolean {
        let Some((bin, request)) = LEAN_BIN.zip(Request::new(obligation)) else {
            return StaticBoolean::Unknown;
        };
        let mut cache = self.outcomes.borrow_mut();
        if let Some(result) = cache.get(&request.sha256) {
            return truth(result.as_ref());
        }
        let elapsed = self.elapsed.get();
        if cache.len() >= MAX_PROOFS || elapsed >= MAX_MODULE_PROOF_TIME {
            return StaticBoolean::Unknown;
        }
        let started = Instant::now();
        let reply = compiler::check(bin, &request, MAX_MODULE_PROOF_TIME - elapsed);
        self.elapsed.set(elapsed.saturating_add(started.elapsed()));
        let result = truth(reply.as_ref());
        cache.insert(request.sha256, reply);
        result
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
            .is_some_and(|reply| reply.outcome == Outcome::ProvedTrue);
        self.ast_elapsed
            .set(elapsed.saturating_add(started.elapsed()));
        cache.insert(request.sha256, proved);
        proved
    }
}

fn truth(reply: Option<&CheckedReply>) -> StaticBoolean {
    match reply.map(|reply| reply.outcome) {
        Some(Outcome::ProvedTrue) => StaticBoolean::True,
        Some(Outcome::ProvedFalse) => StaticBoolean::False,
        Some(Outcome::Unknown) | None => StaticBoolean::Unknown,
    }
}

pub(super) struct ProofContext<'a> {
    cache: &'a ProofCache<'a>,
    function: &'a Function,
    externals: &'a BTreeMap<String, ExternalDefinition>,
    parameters: BTreeMap<&'a str, usize>,
    assumptions: Vec<Assumption>,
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
        let mut parameters = BTreeMap::new();
        if LEAN_BIN.is_some() {
            for (index, (parameter, parameter_type)) in function
                .parameters
                .iter()
                .zip(&signature.parameters)
                .enumerate()
            {
                if *parameter_type == Type::Int
                    && !statements_bind_name(&function.body, &parameter.name)
                {
                    parameters.insert(parameter.name.as_str(), index);
                }
            }
        }
        // This prefilter only avoids expensive queries for unsupported bodies.
        // Lean checks the original AST, including types and both arms of each branch.
        let ast = function.source_ast.as_deref().filter(|_| {
            (function.declaration.is_pure()
                || matches!(
                    signature.declaration,
                    FunctionDeclaration::BoundedEffects(_)
                ))
                && signature.parameters.iter().all(ast_value_type)
                && ast_value_type(&signature.returns)
                && function.body.iter().all(|statement| {
                    matches!(
                        statement,
                        Statement::Return { .. }
                            | Statement::If { .. }
                            | Statement::Match { .. }
                            | Statement::Assign { .. }
                            | Statement::AnnotatedAssignment { .. }
                            | Statement::AugmentedAssignment { .. }
                            | Statement::Assert { .. }
                            | Statement::For { .. }
                            | Statement::While { .. }
                            | Statement::Try { .. }
                            | Statement::With { .. }
                            | Statement::Raise { .. }
                            | Statement::Expression { .. }
                            | Statement::Pass(_)
                            | Statement::ModuleImport { .. }
                    )
                })
        });
        Self {
            cache,
            function,
            externals,
            parameters,
            assumptions: Vec::new(),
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

    pub(super) fn guard(&self, expression: &Expression) -> Option<Predicate> {
        LEAN_BIN?;
        let mut budget = MAX_TERM_NODES;
        Some(Predicate {
            span: expression.span(),
            goal: self.boolean(expression, 0, &mut budget)?,
        })
    }

    fn boolean(&self, expression: &Expression, depth: usize, budget: &mut usize) -> Option<Goal> {
        consume_node(depth, budget)?;
        match expression {
            Expression::Compare {
                left,
                operators,
                comparators,
                ..
            } => {
                if operators.len() != comparators.len() || operators.is_empty() {
                    return None;
                }
                let mut left = self.integer(left, depth + 1, budget)?;
                let mut comparisons = Vec::new();
                for (relation, right) in operators.iter().zip(comparators) {
                    let relation = match relation {
                        ComparisonOperator::Equal => Relation::Equal,
                        ComparisonOperator::NotEqual => Relation::NotEqual,
                        ComparisonOperator::Less => Relation::Less,
                        ComparisonOperator::LessEqual => Relation::LessEqual,
                        ComparisonOperator::Greater => Relation::Greater,
                        ComparisonOperator::GreaterEqual => Relation::GreaterEqual,
                        _ => return None,
                    };
                    let right = self.integer(right, depth + 1, budget)?;
                    comparisons.push(Goal::Compare(left, relation, right.clone()));
                    left = right;
                }
                join_goals(comparisons, Goal::And)
            }
            Expression::Boolean {
                operator, values, ..
            } => {
                let join: fn(Box<Goal>, Box<Goal>) -> Goal = match operator {
                    BooleanOperator::And => Goal::And,
                    BooleanOperator::Or => Goal::Or,
                    _ => return None,
                };
                let goals = values
                    .iter()
                    .map(|value| self.boolean(value, depth + 1, budget))
                    .collect::<Option<Vec<_>>>()?;
                join_goals(goals, join)
            }
            Expression::Unary {
                operator: UnaryOperator::Not,
                operand,
                ..
            } => Some(Goal::Not(Box::new(self.boolean(
                operand,
                depth + 1,
                budget,
            )?))),
            Expression::Constant {
                value: ConstantValue::Bool(value),
                ..
            } => Some(Goal::Constant(*value)),
            _ => None,
        }
    }

    pub(super) fn prove(&self, predicate: &Predicate) -> StaticBoolean {
        if self.assumptions.is_empty() && predicate.goal.varies_for_unconstrained_parameters() {
            return StaticBoolean::Unknown;
        }
        if self.ast_proves_totality() {
            return StaticBoolean::Unknown;
        }
        let mut symbols = BTreeSet::new();
        predicate.goal.symbols(&mut symbols);
        for assumption in &self.assumptions {
            assumption.predicate.goal.symbols(&mut symbols);
        }
        self.cache.check(&Obligation {
            version: VERSION,
            source_sha256: &self.function.source_sha256,
            function_span: self.function.span,
            symbols: &symbols.into_iter().collect::<Vec<_>>(),
            assumptions: &self.assumptions,
            target: predicate,
        })
    }

    pub(super) fn depth(&self) -> usize {
        self.assumptions.len()
    }

    pub(super) fn push(&mut self, predicate: Option<&Predicate>, is_true: bool) -> usize {
        let previous_len = self.depth();
        if previous_len < MAX_ASSUMPTIONS
            && let Some(predicate) = predicate
        {
            self.assumptions.push(Assumption {
                predicate: predicate.clone(),
                is_true,
            });
        }
        previous_len
    }

    pub(super) fn restore(&mut self, previous_len: usize) {
        self.assumptions.truncate(previous_len);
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
            if let Some(name) = exception.as_str().strip_prefix("builtins.") {
                allowed.push(name);
            }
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

    pub(super) fn nonzero(&self, expression: &Expression) -> bool {
        self.prove_integer(expression, |term| {
            Goal::Compare(term, Relation::NotEqual, Integer::Literal("0".to_owned()))
        })
    }

    pub(super) fn tuple_index_in_bounds(&self, expression: &Expression, len: usize) -> bool {
        self.prove_integer(expression, |index| Goal::TupleBounds(index, len))
    }

    fn prove_integer(&self, expression: &Expression, goal: impl FnOnce(Integer) -> Goal) -> bool {
        if LEAN_BIN.is_none() {
            return false;
        }
        let mut budget = MAX_TERM_NODES;
        self.integer(expression, 0, &mut budget)
            .is_some_and(|term| {
                self.prove(&Predicate {
                    span: expression.span(),
                    goal: goal(term),
                }) == StaticBoolean::True
            })
    }

    fn integer(
        &self,
        expression: &Expression,
        depth: usize,
        budget: &mut usize,
    ) -> Option<Integer> {
        consume_node(depth, budget)?;
        match expression {
            Expression::Name { identifier, .. } => self
                .parameters
                .get(identifier.as_str())
                .copied()
                .map(Integer::Parameter),
            Expression::Constant {
                value: ConstantValue::Int(value),
                ..
            } => {
                let digits = value.strip_prefix('-').unwrap_or(value);
                (!digits.is_empty()
                    && digits.len() <= 64
                    && digits.bytes().all(|b| b.is_ascii_digit()))
                .then(|| Integer::Literal(value.clone()))
            }
            Expression::Unary {
                operator, operand, ..
            } => {
                let value = self.integer(operand, depth + 1, budget)?;
                match operator {
                    UnaryOperator::Positive => Some(value),
                    UnaryOperator::Negative => Some(Integer::Negate(Box::new(value))),
                    _ => None,
                }
            }
            Expression::Binary {
                operator,
                left,
                right,
                ..
            } => {
                let operator = match operator {
                    BinaryOperator::Add => Arithmetic::Add,
                    BinaryOperator::Subtract => Arithmetic::Subtract,
                    BinaryOperator::Multiply => Arithmetic::Multiply,
                    _ => return None,
                };
                Some(Integer::Binary(
                    Box::new(self.integer(left, depth + 1, budget)?),
                    operator,
                    Box::new(self.integer(right, depth + 1, budget)?),
                ))
            }
            _ => None,
        }
    }
}

fn ast_scalar_type(kind: &Type) -> bool {
    matches!(
        kind,
        Type::Int | Type::Bool | Type::None | Type::Str | Type::Bytes
    )
}

fn ast_value_type(kind: &Type) -> bool {
    match kind {
        Type::FrozenSet(element) | Type::TupleVariadic(element) => ast_scalar_type(element),
        Type::FrozenMap(key, value) => ast_scalar_type(key) && ast_scalar_type(value),
        Type::TupleFixed(elements) => elements.iter().all(ast_value_type),
        Type::Option(element) => ast_value_type(element),
        Type::PureCallable {
            parameters,
            returns,
        } => {
            parameters
                .iter()
                .all(|kind| kind.is_data_value() && ast_value_type(kind))
                && returns.is_data_value()
                && ast_value_type(returns)
        }
        Type::Result(success, failure) => ast_value_type(success) && ast_value_type(failure),
        Type::Record { fields, .. } => fields.iter().all(|(_, kind)| ast_value_type(kind)),
        _ => ast_scalar_type(kind),
    }
}

fn consume_node(depth: usize, budget: &mut usize) -> Option<()> {
    if depth >= MAX_TERM_DEPTH {
        return None;
    }
    *budget = budget.checked_sub(1)?;
    Some(())
}

fn join_goals(goals: Vec<Goal>, join: fn(Box<Goal>, Box<Goal>) -> Goal) -> Option<Goal> {
    let mut goals = goals.into_iter().rev();
    let last = goals.next()?;
    Some(goals.fold(last, |right, left| join(Box::new(left), Box::new(right))))
}
