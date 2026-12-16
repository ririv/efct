//! Versioned wire format for the closed integer fragment checked by Lean.

use std::sync::OnceLock;

use efct_model::{Effect, ExternalEffect, PartialBehavior};
use efct_protocol::SourceSpan;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::api_model::{self, ApiEffect, Operation, OperationEffects};
use crate::external::{ExternalDefinition, TrustLevel};
use crate::types::Type;

pub(super) const VERSION: u8 = 1;
pub(super) const AST_VERSION: u8 = 15;
const LEAN_REVISION: &str = "68218e876d2a38b1985b8590fff244a83c321783";

#[derive(Serialize)]
pub(super) struct Obligation<'a> {
    pub version: u8,
    pub source_sha256: &'a str,
    pub function_span: SourceSpan,
    pub symbols: &'a [usize],
    pub assumptions: &'a [Assumption],
    pub target: &'a Predicate,
}

#[derive(Clone, Serialize)]
pub(in super::super) struct Predicate {
    pub(super) span: SourceSpan,
    pub(super) goal: Goal,
}

#[derive(Clone, Serialize)]
pub(super) struct Assumption {
    pub predicate: Predicate,
    pub is_true: bool,
}

#[derive(Clone, Serialize)]
#[serde(tag = "kind", content = "args", rename_all = "snake_case")]
pub(super) enum Goal {
    Compare(Integer, Relation, Integer),
    TupleBounds(Integer, usize),
    And(Box<Self>, Box<Self>),
    Or(Box<Self>, Box<Self>),
    Not(Box<Self>),
    Constant(bool),
}

impl Goal {
    pub(super) fn varies_for_unconstrained_parameters(&self) -> bool {
        match self {
            Self::Compare(Integer::Parameter(left), _, Integer::Parameter(right)) => left != right,
            Self::Compare(Integer::Parameter(_), _, Integer::Literal(_))
            | Self::Compare(Integer::Literal(_), _, Integer::Parameter(_))
            | Self::TupleBounds(Integer::Parameter(_), _) => true,
            Self::Not(goal) => goal.varies_for_unconstrained_parameters(),
            _ => false,
        }
    }

    pub(super) fn symbols(&self, symbols: &mut std::collections::BTreeSet<usize>) {
        match self {
            Self::Compare(left, _, right) => {
                left.symbols(symbols);
                right.symbols(symbols);
            }
            Self::TupleBounds(index, _) => index.symbols(symbols),
            Self::And(left, right) | Self::Or(left, right) => {
                left.symbols(symbols);
                right.symbols(symbols);
            }
            Self::Not(goal) => goal.symbols(symbols),
            Self::Constant(_) => {}
        }
    }
}

#[derive(Clone, Serialize)]
#[serde(tag = "kind", content = "args", rename_all = "snake_case")]
pub(super) enum Integer {
    Parameter(usize),
    Literal(String),
    Negate(Box<Self>),
    Binary(Box<Self>, Arithmetic, Box<Self>),
}

impl Integer {
    fn symbols(&self, symbols: &mut std::collections::BTreeSet<usize>) {
        match self {
            Self::Parameter(index) => {
                symbols.insert(*index);
            }
            Self::Literal(_) => {}
            Self::Negate(operand) => operand.symbols(symbols),
            Self::Binary(left, _, right) => {
                left.symbols(symbols);
                right.symbols(symbols);
            }
        }
    }
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Arithmetic {
    Add,
    Subtract,
    Multiply,
}

#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Relation {
    Equal,
    NotEqual,
    Less,
    LessEqual,
    Greater,
    GreaterEqual,
}

#[derive(Serialize)]
pub(super) struct AstObligation<'a> {
    pub version: u8,
    pub function_span: SourceSpan,
    pub module_initializer: bool,
    pub module: &'a str,
    pub ast: Option<&'a str>,
    pub project_sources: Option<&'a std::collections::BTreeMap<&'a str, &'a str>>,
    pub builtin_len: bool,
    pub builtin_sum: bool,
    pub builtin_str: bool,
    pub builtin_print: bool,
    pub allowed_external: &'a [&'a str],
    pub allow_divergence: bool,
    pub builtin_frozen_set: bool,
    pub builtin_range: bool,
    pub builtin_exceptions: bool,
    pub allowed_raises: &'a [&'a str],
    pub allowed_group_leaves: &'a [&'a str],
    pub registered_symbols: &'a [&'a str],
    pub api_operations: &'a [AstApiOperation<'a>],
    pub registered_operations: &'a [AstApiOperation<'a>],
}

#[derive(Serialize)]
pub(super) struct AstApiOperation<'a> {
    name: &'a str,
    parameters: Vec<AstValueKind>,
    returns: AstValueKind,
    external: Vec<&'static str>,
    raises: Vec<&'a str>,
    group_leaves: Vec<&'a str>,
    diverges: bool,
    mode: Option<AstApiMode>,
}

#[derive(Clone, Copy, Serialize)]
struct AstApiMode {
    parameter: usize,
    literals: &'static [&'static str],
}

#[derive(Serialize)]
#[serde(tag = "kind", content = "args", rename_all = "snake_case")]
enum AstValueKind {
    Unit,
    Bool,
    Int,
    Str,
    Bytes,
    Opaque,
    Tuple(Vec<Self>),
    Variadic(Box<Self>),
    Optional(Box<Self>),
    FrozenSet(Box<Self>),
    FrozenMap(Box<Self>, Box<Self>),
    Result(Box<Self>, Box<Self>),
}

impl AstValueKind {
    fn scalar(kind: &Type) -> Option<Self> {
        match kind {
            Type::None => Some(Self::Unit),
            Type::Bool => Some(Self::Bool),
            Type::Int => Some(Self::Int),
            Type::Str => Some(Self::Str),
            Type::Bytes => Some(Self::Bytes),
            _ => None,
        }
    }

    fn data(kind: &Type) -> Option<Self> {
        match kind {
            Type::TupleFixed(items) => Some(Self::Tuple(
                items.iter().map(Self::data).collect::<Option<_>>()?,
            )),
            Type::TupleVariadic(item) => Some(Self::Variadic(Box::new(Self::scalar(item)?))),
            Type::Option(item) => Some(Self::Optional(Box::new(Self::data(item)?))),
            Type::FrozenSet(item) => Some(Self::FrozenSet(Box::new(Self::scalar(item)?))),
            Type::FrozenMap(key, value) => Some(Self::FrozenMap(
                Box::new(Self::scalar(key)?),
                Box::new(Self::scalar(value)?),
            )),
            Type::Result(success, failure) => Some(Self::Result(
                Box::new(Self::data(success)?),
                Box::new(Self::data(failure)?),
            )),
            _ => Self::scalar(kind),
        }
    }
}

pub(super) fn ast_api_operations() -> &'static [AstApiOperation<'static>] {
    static OPERATIONS: OnceLock<Vec<AstApiOperation<'static>>> = OnceLock::new();
    OPERATIONS.get_or_init(|| {
        api_model::operations()
            .flat_map(|operation| match operation.effects {
                OperationEffects::Fixed(effects) => ast_api_operation(operation, effects, None)
                    .into_iter()
                    .collect(),
                OperationEffects::FileOpenMode { parameter }
                    if parameter >= operation.parameters.len() =>
                {
                    ast_api_operation(operation, api_model::DEFAULT_FILE_OPEN, None)
                        .into_iter()
                        .collect()
                }
                OperationEffects::FileOpenMode { parameter } => api_model::FILE_OPEN_MODES
                    .iter()
                    .filter_map(|(literals, effects)| {
                        ast_api_operation(
                            operation,
                            effects,
                            Some(AstApiMode {
                                parameter,
                                literals,
                            }),
                        )
                    })
                    .collect::<Vec<_>>(),
            })
            .collect()
    })
}

fn ast_api_operation(
    operation: &Operation,
    effects: &[ApiEffect],
    mode: Option<AstApiMode>,
) -> Option<AstApiOperation<'static>> {
    let returns = match operation.returns.to_type() {
        Type::External(_) => AstValueKind::Opaque,
        kind => AstValueKind::data(&kind)?,
    };
    let mut model = AstApiOperation {
        name: operation.name,
        parameters: operation
            .parameters
            .iter()
            .map(|kind| AstValueKind::data(&kind.to_type()))
            .collect::<Option<_>>()?,
        returns,
        external: Vec::new(),
        raises: Vec::new(),
        group_leaves: Vec::new(),
        diverges: false,
        mode,
    };
    for effect in effects {
        match *effect {
            ApiEffect::External(effect) => model.external.push(effect.as_str()),
            ApiEffect::Raise(kind) => model.raises.push(kind.name()),
            ApiEffect::Diverge => model.diverges = true,
        }
    }
    Some(model)
}

pub(super) fn ast_registered_operation(
    definition: &ExternalDefinition,
) -> Option<AstApiOperation<'_>> {
    let mut operation = AstApiOperation {
        name: &definition.path,
        parameters: definition
            .parameters
            .iter()
            .map(AstValueKind::data)
            .collect::<Option<_>>()?,
        returns: AstValueKind::data(&definition.returns)?,
        external: Vec::new(),
        raises: Vec::new(),
        group_leaves: Vec::new(),
        diverges: false,
        mode: None,
    };
    for effect in &definition.effects {
        match effect {
            Effect::External(effect) => operation.external.push(effect.as_str()),
            Effect::Partial(PartialBehavior::Diverge) => operation.diverges = true,
            Effect::Partial(PartialBehavior::Raise(exception))
                if crate::exceptions::resolve_builtin_exception(exception.as_str()).is_some()
                    && exception.as_str() != "builtins.ExceptionGroup" =>
            {
                operation.raises.push(exception.as_str());
            }
            Effect::Partial(PartialBehavior::RaiseGroup(exception))
                if crate::exceptions::resolve_builtin_exception(exception.as_str()).is_some()
                    && exception.as_str() != "builtins.ExceptionGroup" =>
            {
                operation.group_leaves.push(exception.as_str());
            }
            Effect::Partial(_) => return None,
        }
    }
    if matches!(definition.trust, TrustLevel::Unsafe(_)) {
        operation.external.push(ExternalEffect::Unsafe.as_str());
    }
    Some(operation)
}

pub(super) struct Request {
    pub payload: String,
    pub sha256: String,
}

impl Request {
    pub(super) fn new(obligation: &impl Serialize) -> Option<Self> {
        let payload = serde_json::to_string(obligation).ok()?;
        let sha256 = format!("{:x}", Sha256::digest(payload.as_bytes()));
        Some(Self { payload, sha256 })
    }

    pub(super) fn decode_reply(&self, bytes: &[u8]) -> Option<CheckedReply> {
        let reply: CheckedReply = serde_json::from_slice(bytes).ok()?;
        (reply.version == VERSION
            && reply.request_sha256 == self.sha256
            && reply.lean_revision == LEAN_REVISION)
            .then_some(reply)
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct CheckedReply {
    version: u8,
    request_sha256: String,
    lean_revision: String,
    pub outcome: Outcome,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(super) enum Outcome {
    ProvedTrue,
    ProvedFalse,
    Unknown,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_digest_binds_the_source_and_goal_location() {
        let span = SourceSpan {
            start_line: 2,
            start_utf8_byte: 4,
            end_line: 2,
            end_utf8_byte: 8,
        };
        let target = Predicate {
            span,
            goal: Goal::Constant(true),
        };
        let shifted = Predicate {
            span: SourceSpan {
                start_line: 3,
                end_line: 3,
                ..span
            },
            ..target.clone()
        };
        let first_source = "a".repeat(64);
        let second_source = "b".repeat(64);
        let request = |source, target| {
            Request::new(&Obligation {
                version: VERSION,
                source_sha256: source,
                function_span: span,
                symbols: &[],
                assumptions: &[],
                target,
            })
            .unwrap()
            .sha256
        };
        let original = request(&first_source, &target);
        assert_eq!(original, request(&first_source, &target));
        assert_ne!(original, request(&second_source, &target));
        assert_ne!(original, request(&first_source, &shifted));
    }

    #[test]
    fn reply_must_match_the_request_and_the_pinned_backend() {
        let request = Request {
            payload: "{}".to_owned(),
            sha256: "a".repeat(64),
        };
        let reply = |version, sha, revision, outcome| {
            serde_json::json!({
                "version": version,
                "request_sha256": sha,
                "lean_revision": revision,
                "outcome": outcome,
            })
            .to_string()
        };
        let exact = reply(VERSION, &request.sha256, LEAN_REVISION, "proved_true");
        assert_eq!(
            request
                .decode_reply(exact.as_bytes())
                .map(|reply| reply.outcome),
            Some(Outcome::ProvedTrue),
        );
        for invalid in [
            reply(VERSION + 1, &request.sha256, LEAN_REVISION, "proved_true"),
            reply(VERSION, &"b".repeat(64), LEAN_REVISION, "proved_true"),
            reply(VERSION, &request.sha256, "other", "proved_true"),
            reply(VERSION, &request.sha256, LEAN_REVISION, "unrecognized"),
            format!("{exact}{exact}"),
        ] {
            assert!(request.decode_reply(invalid.as_bytes()).is_none());
        }
    }
}
