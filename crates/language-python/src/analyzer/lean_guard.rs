//! Proof obligations over immutable, exact Python integer parameters.
mod compiler;

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::{self, Display, Write};
use std::time::{Duration, Instant};

use efct_protocol::{BinaryOperator, ComparisonOperator, ConstantValue, UnaryOperator};

use crate::hir::{Expression, Function};
use crate::types::Type;

use super::FunctionSignature;
use super::typing::{StaticBoolean, statements_bind_name};

const LEAN_BIN: Option<&str> = option_env!("EFCT_EXPERIMENTAL_LEAN_BIN");
const MAX_PROOFS: usize = 32;
const MAX_MODULE_PROOF_TIME: Duration = Duration::from_secs(12);
const MAX_ASSUMPTIONS: usize = 8;
const MAX_TERM_DEPTH: usize = 12;
const MAX_TERM_NODES: usize = 64;

#[derive(Default)]
pub(super) struct ProofCache {
    outcomes: RefCell<BTreeMap<String, StaticBoolean>>,
    elapsed: Cell<Duration>,
}

impl ProofCache {
    fn check(&self, script: String) -> StaticBoolean {
        let Some(bin) = LEAN_BIN else {
            return StaticBoolean::Unknown;
        };
        let mut cache = self.outcomes.borrow_mut();
        if let Some(&result) = cache.get(&script) {
            return result;
        }
        let elapsed = self.elapsed.get();
        if cache.len() >= MAX_PROOFS || elapsed >= MAX_MODULE_PROOF_TIME {
            return StaticBoolean::Unknown;
        }
        let started = Instant::now();
        let result = compiler::check(bin, &script, MAX_MODULE_PROOF_TIME - elapsed);
        self.elapsed.set(elapsed.saturating_add(started.elapsed()));
        cache.insert(script, result);
        result
    }
}

pub(super) struct ProofContext<'a> {
    cache: &'a ProofCache,
    parameters: BTreeMap<&'a str, usize>,
    assumptions: Vec<(Predicate, bool)>,
}

impl<'a> ProofContext<'a> {
    pub(super) fn new(
        cache: &'a ProofCache,
        function: &'a Function,
        signature: &FunctionSignature,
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
        Self {
            cache,
            parameters,
            assumptions: Vec::new(),
        }
    }

    pub(super) fn guard(&self, expression: &Expression) -> Option<Predicate> {
        LEAN_BIN?;
        let Expression::Compare {
            left,
            operators,
            comparators,
            ..
        } = expression
        else {
            return None;
        };
        let ([operator], [right]) = (operators.as_slice(), comparators.as_slice()) else {
            return None;
        };
        let relation = match operator {
            ComparisonOperator::Equal => Relation::Equal,
            ComparisonOperator::NotEqual => Relation::NotEqual,
            ComparisonOperator::Less => Relation::Less,
            ComparisonOperator::LessEqual => Relation::LessEqual,
            ComparisonOperator::Greater => Relation::Greater,
            ComparisonOperator::GreaterEqual => Relation::GreaterEqual,
            _ => return None,
        };
        let mut budget = MAX_TERM_NODES;
        Some(Predicate(Goal::Compare(
            self.integer(left, 0, &mut budget)?,
            relation,
            self.integer(right, 0, &mut budget)?,
        )))
    }

    pub(super) fn prove(&self, predicate: &Predicate) -> StaticBoolean {
        if self.assumptions.is_empty() && predicate.0.varies_for_unconstrained_parameters() {
            return StaticBoolean::Unknown;
        }
        let mut parameters = BTreeSet::new();
        predicate.0.parameters(&mut parameters);
        for (assumption, _) in &self.assumptions {
            assumption.0.parameters(&mut parameters);
        }
        let mut prefix = String::new();
        if !parameters.is_empty() {
            prefix.push('∀');
            for index in parameters {
                write!(prefix, " (v{index} : Int)").expect("writing to a String cannot fail");
            }
            prefix.push_str(", ");
        }
        for (assumption, is_true) in &self.assumptions {
            let negation = if *is_true { "" } else { "¬ " };
            write!(prefix, "{negation}({}) → ", assumption.0)
                .expect("writing to a String cannot fail");
        }
        // Prove the two bounds separately so omega emits a constructive conjunction.
        let tactic = match &predicate.0 {
            Goal::TupleBounds(..) => "constructor <;> omega",
            Goal::Compare(..) => "omega",
        };
        self.cache.check(format!(
            "def efct_expected : Prop := ({prefix}({0})) ∨ ({prefix}¬ ({0}))\ntheorem efct_guard : efct_expected := by\n  first\n  | left; intros; {tactic}\n  | right; intros; omega\n",
            predicate.0,
        ))
    }

    pub(super) fn depth(&self) -> usize {
        self.assumptions.len()
    }

    pub(super) fn push(&mut self, predicate: Option<&Predicate>, is_true: bool) -> usize {
        let previous_len = self.depth();
        if previous_len < MAX_ASSUMPTIONS
            && let Some(predicate) = predicate
        {
            self.assumptions.push((predicate.clone(), is_true));
        }
        previous_len
    }

    pub(super) fn restore(&mut self, previous_len: usize) {
        self.assumptions.truncate(previous_len);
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
            .is_some_and(|term| self.prove(&Predicate(goal(term))) == StaticBoolean::True)
    }

    fn integer(
        &self,
        expression: &Expression,
        depth: usize,
        budget: &mut usize,
    ) -> Option<Integer> {
        if depth >= MAX_TERM_DEPTH {
            return None;
        }
        *budget = budget.checked_sub(1)?;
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

#[derive(Clone)]
pub(super) struct Predicate(Goal);

#[derive(Clone)]
enum Goal {
    Compare(Integer, Relation, Integer),
    TupleBounds(Integer, usize),
}

impl Goal {
    fn varies_for_unconstrained_parameters(&self) -> bool {
        match self {
            Self::Compare(Integer::Parameter(left), _, Integer::Parameter(right)) => left != right,
            Self::Compare(Integer::Parameter(_), _, Integer::Literal(_))
            | Self::Compare(Integer::Literal(_), _, Integer::Parameter(_))
            | Self::TupleBounds(Integer::Parameter(_), _) => true,
            _ => false,
        }
    }

    fn parameters(&self, names: &mut BTreeSet<usize>) {
        match self {
            Self::Compare(left, _, right) => {
                left.parameters(names);
                right.parameters(names);
            }
            Self::TupleBounds(index, _) => index.parameters(names),
        }
    }
}

impl Display for Goal {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Compare(left, relation, right) => write!(formatter, "{left} {relation} {right}"),
            Self::TupleBounds(index, len) => {
                write!(
                    formatter,
                    "-({len} : Int) ≤ {index} ∧ {index} < ({len} : Int)"
                )
            }
        }
    }
}

#[derive(Clone)]
enum Integer {
    Parameter(usize),
    Literal(String),
    Negate(Box<Self>),
    Binary(Box<Self>, Arithmetic, Box<Self>),
}

impl Integer {
    fn parameters(&self, names: &mut BTreeSet<usize>) {
        match self {
            Self::Parameter(index) => {
                names.insert(*index);
            }
            Self::Literal(_) => {}
            Self::Negate(operand) => operand.parameters(names),
            Self::Binary(left, _, right) => {
                left.parameters(names);
                right.parameters(names);
            }
        }
    }
}

impl Display for Integer {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Parameter(index) => write!(formatter, "v{index}"),
            Self::Literal(value) => write!(formatter, "({value} : Int)"),
            Self::Negate(operand) => write!(formatter, "(-{operand})"),
            Self::Binary(left, operator, right) => write!(formatter, "({left} {operator} {right})"),
        }
    }
}

#[derive(Clone, Copy)]
enum Arithmetic {
    Add,
    Subtract,
    Multiply,
}

impl Display for Arithmetic {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Add => "+",
            Self::Subtract => "-",
            Self::Multiply => "*",
        })
    }
}

#[derive(Clone, Copy)]
enum Relation {
    Equal,
    NotEqual,
    Less,
    LessEqual,
    Greater,
    GreaterEqual,
}

impl Display for Relation {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::Equal => "=",
            Self::NotEqual => "≠",
            Self::Less => "<",
            Self::LessEqual => "≤",
            Self::Greater => ">",
            Self::GreaterEqual => "≥",
        })
    }
}
