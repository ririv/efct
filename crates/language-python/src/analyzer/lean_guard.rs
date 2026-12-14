//! Experimental Lean-backed reachability for exact Python integer guards.
//! The ordinary verifier remains the default. Only a trusted build can opt in.
use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use efct_protocol::{BinaryOperator, ComparisonOperator, ConstantValue, UnaryOperator};

use crate::hir::Expression;
use crate::types::Type;

use super::typing::StaticBoolean;

const LEAN_BIN: Option<&str> = option_env!("EFCT_EXPERIMENTAL_LEAN_BIN");
const MAX_SCRIPT_BYTES: usize = 2048;
const MAX_DEPTH: usize = 16;
const TIMEOUT: Duration = Duration::from_secs(5);

/// All variables are universally quantified exact integers; no path facts,
/// source identifiers, external calls or user-supplied Lean code are trusted.
pub(super) fn prove_guard(
    expression: &Expression,
    locals: &BTreeMap<String, Type>,
) -> StaticBoolean {
    let Some(bin) = LEAN_BIN else {
        return StaticBoolean::Unknown;
    };
    let Some((binders, proposition)) = render_guard(expression, locals) else {
        return StaticBoolean::Unknown;
    };
    let bin = Path::new(bin);
    if check(bin, &binders, &format!("¬ ({proposition})")) {
        StaticBoolean::False
    } else if check(bin, &binders, &proposition) {
        StaticBoolean::True
    } else {
        StaticBoolean::Unknown
    }
}

fn render_guard(
    expression: &Expression,
    locals: &BTreeMap<String, Type>,
) -> Option<(String, String)> {
    let Expression::Compare {
        left,
        operators,
        comparators,
        ..
    } = expression else {
        return None;
    };
    let [operator] = operators.as_slice() else {
        return None;
    };
    let [right] = comparators.as_slice() else {
        return None;
    };
    let operator = match operator {
        ComparisonOperator::Equal => "=",
        ComparisonOperator::NotEqual => "≠",
        ComparisonOperator::Less => "<",
        ComparisonOperator::LessEqual => "≤",
        ComparisonOperator::Greater => ">",
        ComparisonOperator::GreaterEqual => "≥",
        _ => return None,
    };
    let mut variables = BTreeMap::new();
    let lhs = render_int(left, locals, &mut variables, 0)?;
    let rhs = render_int(right, locals, &mut variables, 0)?;
    let binders = (0..variables.len())
        .map(|index| format!(" (v{index} : Int)"))
        .collect::<Vec<_>>()
        .join("");
    Some((binders, format!("{lhs} {operator} {rhs}")))
}

fn render_int(
    expression: &Expression,
    locals: &BTreeMap<String, Type>,
    variables: &mut BTreeMap<String, usize>,
    depth: usize,
) -> Option<String> {
    if depth >= MAX_DEPTH {
        return None;
    }
    let result = match expression {
        Expression::Name { identifier, .. } if locals.get(identifier) == Some(&Type::Int) => {
            let next = variables.len();
            let index = variables.entry(identifier.clone()).or_insert(next);
            format!("v{index}")
        }
        Expression::Constant {
            value: ConstantValue::Int(value),
            ..
        } => {
            let digits = value.strip_prefix('-').unwrap_or(value);
            if digits.is_empty()
                || digits.len() > 64
                || !digits.bytes().all(|byte| byte.is_ascii_digit())
            {
                return None;
            }
            format!("({value} : Int)")
        }
        Expression::Unary { operator, operand, .. } => {
            let operand = render_int(operand, locals, variables, depth + 1)?;
            match operator {
                UnaryOperator::Positive => operand,
                UnaryOperator::Negative => format!("(-{operand})"),
                _ => return None,
            }
        }
        Expression::Binary { operator, left, right, .. } => {
            let operator = match operator {
                BinaryOperator::Add => "+",
                BinaryOperator::Subtract => "-",
                BinaryOperator::Multiply => "*",
                _ => return None,
            };
            let left = render_int(left, locals, variables, depth + 1)?;
            let right = render_int(right, locals, variables, depth + 1)?;
            format!("({left} {operator} {right})")
        }
        _ => return None,
    };
    (result.len() <= MAX_SCRIPT_BYTES).then_some(result)
}

fn check(bin: &Path, binders: &str, proposition: &str) -> bool {
    // Never resolve a compiler through PATH or through a runtime environment
    // override. The build-time path and its entire installed toolchain are TCB.
    if !bin.is_absolute() || !bin.is_file() {
        return false;
    }
    let Some(directory) = bin.parent() else {
        return false;
    };
    let script = format!(
        "import Lean\nset_option warningAsError true\nset_option maxHeartbeats 100000\ntheorem efct_guard{binders} : {proposition} := by omega\n#print axioms efct_guard\n"
    );
    if script.len() > MAX_SCRIPT_BYTES {
        return false;
    }
    let Ok(mut child) = Command::new(bin)
        .arg("--stdin")
        .current_dir(directory)
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return false;
    };
    let sent = child
        .stdin
        .take()
        .is_some_and(|mut stdin| stdin.write_all(script.as_bytes()).is_ok());
    if !sent {
        let _ = child.kill();
        let _ = child.wait();
        return false;
    }
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => {
                let Some(stdout) = child.stdout.take() else {
                    return false;
                };
                let mut output = String::new();
                return stdout.take(4097).read_to_string(&mut output).is_ok()
                    && output.len() <= 4096
                    && accepted_axioms(&output);
            }
            Ok(Some(_)) => return false,
            Ok(None) if started.elapsed() < TIMEOUT => {
                std::thread::sleep(Duration::from_millis(10));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
    }
}

// A conservative audit of the fixed compiler's report. Unknown report formats
// and nonstandard axioms (including sorryAx) never authorize a branch removal.
fn accepted_axioms(output: &str) -> bool {
    let output = output.trim();
    if output == "'efct_guard' does not depend on any axioms" {
        return true;
    }
    let Some(axioms) = output
        .strip_prefix("'efct_guard' depends on axioms:")
        .map(str::trim)
        .and_then(|value| value.strip_prefix('['))
        .and_then(|value| value.strip_suffix(']'))
    else {
        return false;
    };
    axioms.split(',').all(|axiom| {
        matches!(axiom.trim(), "propext" | "Classical.choice" | "Quot.sound")
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use efct_protocol::SourceSpan;

    fn span() -> SourceSpan {
        SourceSpan {
            start_line: 1,
            start_utf8_byte: 0,
            end_line: 1,
            end_utf8_byte: 1,
        }
    }

    fn name(identifier: &str) -> Expression {
        Expression::Name { identifier: identifier.to_owned(), span: span() }
    }

    fn literal(value: &str) -> Expression {
        Expression::Constant { value: ConstantValue::Int(value.to_owned()), span: span() }
    }

    fn guard(operator: ComparisonOperator) -> Expression {
        Expression::Compare {
            left: Box::new(Expression::Binary {
                operator: BinaryOperator::Add,
                left: Box::new(name("x")),
                right: Box::new(literal("1")),
                span: span(),
            }),
            operators: vec![operator],
            comparators: vec![name("x")],
            span: span(),
        }
    }

    #[test]
    fn renders_only_exact_ints_and_fresh_names() {
        let locals = BTreeMap::from([("x".to_owned(), Type::Int)]);
        assert_eq!(
            render_guard(&guard(ComparisonOperator::LessEqual), &locals),
            Some((" (v0 : Int)".to_owned(), "(v0 + (1 : Int)) ≤ v0".to_owned()))
        );
        assert!(render_guard(&guard(ComparisonOperator::LessEqual), &BTreeMap::new()).is_none());
        let bool_locals = BTreeMap::from([("x".to_owned(), Type::Bool)]);
        assert!(render_guard(&guard(ComparisonOperator::LessEqual), &bool_locals).is_none());
        assert!(render_int(&literal("1); sorry"), &locals, &mut BTreeMap::new(), 0).is_none());
    }

    #[test]
    fn rejects_untrusted_axioms_or_unexpected_output() {
        assert!(accepted_axioms("'efct_guard' does not depend on any axioms"));
        assert!(accepted_axioms("'efct_guard' depends on axioms: [propext, Quot.sound]"));
        assert!(!accepted_axioms("'efct_guard' depends on axioms: [sorryAx]"));
        assert!(!accepted_axioms(""));
        assert!(!accepted_axioms("success"));
    }

    #[test]
    fn real_lean_proves_false_and_true_but_not_a_variable_guard() {
        let locals = BTreeMap::from([("x".to_owned(), Type::Int)]);
        let false_guard = guard(ComparisonOperator::LessEqual);
        if LEAN_BIN.is_none() {
            assert_eq!(prove_guard(&false_guard, &locals), StaticBoolean::Unknown);
            return;
        }
        assert_eq!(prove_guard(&false_guard, &locals), StaticBoolean::False);
        assert_eq!(prove_guard(&guard(ComparisonOperator::Greater), &locals), StaticBoolean::True);
        let variable_guard = Expression::Compare {
            left: Box::new(name("x")),
            operators: vec![ComparisonOperator::Greater],
            comparators: vec![literal("0")],
            span: span(),
        };
        assert_eq!(prove_guard(&variable_guard, &locals), StaticBoolean::Unknown);
    }
}
