//! Versioned wire format for the closed integer fragment checked by Lean.

use efct_protocol::SourceSpan;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub(super) const VERSION: u8 = 1;
pub(super) const AST_VERSION: u8 = 10;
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
    pub module: &'a str,
    pub ast: Option<&'a str>,
    pub project_sources: Option<&'a std::collections::BTreeMap<&'a str, &'a str>>,
    pub builtin_len: bool,
    pub builtin_sum: bool,
    pub builtin_str: bool,
    pub builtin_frozen_set: bool,
    pub builtin_range: bool,
    pub builtin_exceptions: bool,
    pub allowed_raises: &'a [&'a str],
    pub allowed_group_leaves: &'a [&'a str],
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
