use std::time::Duration;

#[cfg(unix)]
use std::path::Path;

use super::protocol::{CheckedReply, Request};

#[cfg(unix)]
const CHECKER: &str = concat!(include_str!("prelude.lean"), include_str!("checker.lean"));

#[cfg(unix)]
const PROOF: &str = "
theorem efct_guard : efct_expected := by
  first
  | left; intros; efct_arithmetic
  | right; left; intros; efct_arithmetic
  | right; right; exact True.intro
";

#[cfg(unix)]
pub(super) fn check(bin: &str, request: &Request, remaining: Duration) -> Option<CheckedReply> {
    let payload = lean_literal(request)?;
    let source = format!("def efct_expected : Prop := efct_obligation {payload}\n{PROOF}");
    audit(bin, request, &payload, &source, remaining)
}

#[cfg(unix)]
fn lean_literal(request: &Request) -> Option<String> {
    // The raw literal is the sole interpolation point for request data. Its
    // delimiter cannot occur in a serialized request accepted here.
    (request.payload.len() <= 8192 && !request.payload.contains('#'))
        .then(|| format!("r#\"{}\"#", request.payload))
}

#[cfg(unix)]
const AST_CHECKER: &str = concat!(include_str!("prelude.lean"), include_str!("ast.lean"));

#[cfg(unix)]
const AST_PROOF: &str = "
macro \"efct_ast_simplify\" : tactic => `(tactic|
  simp only [EfctAst.Term.eval, EfctAst.Arithmetic.eval, EfctAst.Relation.eval,
    EfctAst.bindIf, EfctAst.bindOk, EfctAst.bindError,
    EfctAst.completedIf, EfctAst.completedOk, EfctAst.completedError,
    EfctAst.attemptIf, EfctAst.attemptOk, EfctAst.attemptRaised,
    EfctAst.Value.invoke, EfctAst.Value.textMethod, EfctAst.Value.exceptionString,
    EfctAst.ExceptionKind.keyRepr,
    EfctAst.Value.asInt, EfctAst.Value.asBool, EfctAst.Value.isNone, EfctAst.Value.unwrap,
    EfctAst.Value.resultIsOk, EfctAst.Value.resultPayload,
    EfctAst.Value.asKey, EfctAst.Value.freeze, EfctAst.keysOf, EfctAst.sameMembers,
    EfctAst.Value.lookupKey, EfctAst.lookupEntry, EfctAst.buildMap,
    EfctAst.Key.integer.injEq, EfctAst.Key.text.injEq, EfctAst.Key.bytes.injEq,
    List.reverse_cons, List.reverse_nil, eq_self,
    EfctAst.Value.length, EfctAst.Value.sum, EfctAst.sumValues, EfctAst.Value.concatenate, EfctAst.Value.iterationCount,
    EfctAst.Value.iterationElement, EfctAst.makeRange,
    EfctAst.Relation.compareValues, EfctAst.Relation.ordered, EfctAst.compareUnits,
    EfctAst.Value.asTuple, EfctAst.Value.subscript, EfctAst.Value.atOffset, EfctAst.Value.atPosition,
    EfctAst.signedOffset, EfctAst.Value.tupleElement,
    EfctAst.integers, EfctAst.recursiveLocals, EfctAst.Eval.callBelow, EfctAst.rank,
    List.getElem?_cons_zero, List.getElem?_cons_succ, Option.getD_some,
    EfctAst.extend, Int.reduceEq, Int.reduceLT, Int.reduceLE, Int.reduceAdd,
    List.length_cons, List.length_nil, List.length_append, List.cons_append, List.nil_append,
    Int.natCast_add, Int.ofNat_zero, Int.ofNat_eq_natCast, Int.toNat_natCast, Int.sub_zero, Int.zero_sub, Int.mul_one, Int.zero_add, Int.add_zero,
    Nat.succ.injEq, Nat.succ_ne_zero, Nat.reduceEqDiff, Nat.reduceLT, Nat.reduceSub, Nat.reduceAdd,
    Bool.false_eq_true, Bool.true_and, Bool.false_and, Bool.not_true, Bool.not_false, decide_true, decide_false,
    if_true, if_false, List.any_cons, List.any_nil, Bool.true_or, Bool.false_or,
    Bool.or_true, Bool.or_false, Bool.and_true, Bool.and_false,
    EfctAst.ExceptionKind.matches, EfctAst.ExceptionKind.allowed, List.all_cons, List.all_nil,
    EfctAst.ExceptionKind.partition, EfctAst.ExceptionKind.suppress,
    EfctAst.ExceptionKind.merge, EfctAst.ExceptionKind.leaves, EfctAst.ExceptionKind.nonemptyGroup,
    EfctAst.Value.asException, EfctAst.Value.optionalException, EfctAst.Value.fromException,
    EfctAst.exceptionLeaves, EfctAst.loadExceptions, Option.toList, EfctAst.sameExceptionName, String.reduceBEq, Prod.fst, List.flatMap_cons, List.flatMap_nil,
    List.filter_cons, List.filter_nil, Prod.snd,
    decide_eq_true_eq])
set_option linter.unusedSimpArgs false in
theorem efct_ast_total : EfctAst.Total efct_ast_program := by
  intro input
  unfold efct_ast_program
  efct_ast_simplify
  all_goals
    repeat' first
      | apply EfctAst.completedRecursion <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedRecursionBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedRecursionAttempt <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedLoopBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedFoldBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedIterationBind <;> intros
      | apply EfctAst.completedIterationAttempt <;> intros
      | split <;> (try simp only [Decidable.not_not] at *) <;>
        (first | rfl | (try simp only [EfctAst.completedOk, EfctAst.completedError, if_pos, if_neg, *]))
      | rfl
      | contradiction
      | omega
      | efct_squares; omega
";

#[cfg(unix)]
pub(super) fn check_ast(bin: &str, request: &Request, remaining: Duration) -> Option<CheckedReply> {
    if request.payload.len() > 2 * crate::MAX_LEAN_AST_BYTES + 512 {
        return None;
    }
    let payload = ast_literal(&request.payload)?;
    let digest = &request.sha256;
    let proof = format!(
        "def efct_ast_program : EfctAst.Term := efct_decode_ast {payload}\n{AST_PROOF}\nefct_audit_ast {payload} \"{digest}\"\n"
    );
    #[cfg(efct_precompiled_ast)]
    if let Some(checker) = precompiled::Checker::stage() {
        let imports = "import EfctAst\nset_option warningAsError true\nset_option Elab.async false\nset_option maxHeartbeats 100000\n";
        return run(
            bin,
            request,
            &format!("{imports}{proof}"),
            remaining.min(Duration::from_secs(20)),
            Some(checker.path()),
        );
    }
    run(
        bin,
        request,
        &format!("{AST_CHECKER}\n{proof}"),
        remaining.min(Duration::from_secs(20)),
        None,
    )
}

#[cfg(unix)]
fn ast_literal(payload: &str) -> Option<String> {
    // The complete AST may contain user strings. Choose a raw-string delimiter
    // that cannot occur in the payload, or decline the request.
    (1..=8).find_map(|length| {
        let fence = "#".repeat(length);
        (!payload.contains(&format!("\"{fence}"))).then(|| format!("r{fence}\"{payload}\"{fence}"))
    })
}

#[cfg(unix)]
fn audit(
    bin: &str,
    request: &Request,
    payload: &str,
    theorem: &str,
    remaining: Duration,
) -> Option<CheckedReply> {
    let digest = &request.sha256;
    let source = format!("{CHECKER}\n{theorem}\nefct_audit {payload} \"{digest}\"\n");
    run(
        bin,
        request,
        &source,
        remaining.min(Duration::from_secs(5)),
        None,
    )
}

#[cfg(unix)]
fn run(
    bin: &str,
    request: &Request,
    source: &str,
    remaining: Duration,
    import_path: Option<&Path>,
) -> Option<CheckedReply> {
    use std::process::Command;

    let bin = Path::new(bin);
    let directory = bin
        .parent()
        .filter(|_| bin.is_absolute() && bin.is_file())?;
    let mut command = Command::new(bin);
    command
        .args(["--stdin", "-j", "1", "-M", "2048"])
        .current_dir(directory)
        .env_clear();
    if let Some(import_path) = import_path {
        command.env("LEAN_PATH", import_path);
    }
    let reply = unix::exchange(command, source.as_bytes(), remaining)?;
    request.decode_reply(&reply)
}

#[cfg(not(unix))]
pub(super) fn check(_bin: &str, _request: &Request, _remaining: Duration) -> Option<CheckedReply> {
    None
}

#[cfg(not(unix))]
pub(super) fn check_ast(
    _bin: &str,
    _request: &Request,
    _remaining: Duration,
) -> Option<CheckedReply> {
    None
}

#[cfg(all(unix, efct_precompiled_ast))]
mod precompiled {
    use std::fs::{self, DirBuilder, File};
    use std::io::Read;
    use std::os::unix::fs::DirBuilderExt;
    use std::path::{Path, PathBuf};

    const MODULE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/EfctAst.olean"));

    pub(super) struct Checker(PathBuf);

    impl Checker {
        pub(super) fn stage() -> Option<Self> {
            let parent = std::env::temp_dir().canonicalize().ok()?;
            let mut nonce = [0; 16];
            File::open("/dev/urandom")
                .ok()?
                .read_exact(&mut nonce)
                .ok()?;
            let directory = parent.join(format!("efct-lean-{:032x}", u128::from_ne_bytes(nonce)));
            DirBuilder::new().mode(0o700).create(&directory).ok()?;
            let checker = Self(directory);
            fs::write(checker.0.join("EfctAst.olean"), MODULE).ok()?;
            Some(checker)
        }

        pub(super) fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for Checker {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
}

#[cfg(unix)]
mod unix {
    use std::io::{self, Read, Write};
    use std::net::Shutdown;
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixStream;
    use std::process::{Child, Command, Stdio};
    use std::time::{Duration, Instant};

    const MAX_OUTPUT_BYTES: usize = 256;

    pub(super) fn exchange(
        mut command: Command,
        input: &[u8],
        timeout: Duration,
    ) -> Option<Vec<u8>> {
        let (mut parent, peer) = UnixStream::pair().ok()?;
        parent.set_nonblocking(true).ok()?;
        let started = Instant::now();
        let mut child = command
            .stdin(OwnedFd::from(peer.try_clone().ok()?))
            .stdout(OwnedFd::from(peer))
            .stderr(Stdio::null())
            .spawn()
            .ok()?;
        // Command can retain its configured descriptors after spawning.
        drop(command);

        let result = exchange_with_child(&mut parent, &mut child, input, started, timeout);
        if result.is_none() {
            let _ = child.kill();
            let _ = child.wait();
        }
        result
    }

    fn exchange_with_child(
        stream: &mut UnixStream,
        child: &mut Child,
        mut remaining: &[u8],
        started: Instant,
        timeout: Duration,
    ) -> Option<Vec<u8>> {
        let mut output = Vec::new();
        let mut chunk = [0; MAX_OUTPUT_BYTES + 1];
        let mut input_closed = false;
        let mut eof = false;
        while started.elapsed() < timeout {
            if !remaining.is_empty() {
                match stream.write(remaining) {
                    Ok(0) => return None,
                    Ok(count) => remaining = &remaining[count..],
                    Err(error) if retryable(&error) => {}
                    Err(_) => return None,
                }
            }
            if remaining.is_empty() && !input_closed {
                stream.shutdown(Shutdown::Write).ok()?;
                input_closed = true;
            }
            if !eof {
                match stream.read(&mut chunk) {
                    Ok(0) => eof = true,
                    Ok(count) if output.len() + count <= MAX_OUTPUT_BYTES => {
                        output.extend_from_slice(&chunk[..count]);
                    }
                    Ok(_) => return None,
                    Err(error) if retryable(&error) => {}
                    Err(_) => return None,
                }
            }
            if let Some(status) = child.try_wait().ok()? {
                if !status.success() {
                    return None;
                }
                if eof && input_closed {
                    return Some(output);
                }
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        None
    }

    fn retryable(error: &io::Error) -> bool {
        matches!(
            error.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
        )
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn enforces_output_size_exit_status_and_deadline() {
            let test = |script: &str, input: &[u8], timeout| {
                let mut command = Command::new("/bin/sh");
                command.args(["-c", script]);
                exchange(command, input, timeout)
            };
            let normal = Duration::from_secs(2);
            assert_eq!(
                test("read value; printf '%s' \"$value\"", b"ok\n", normal),
                Some(b"ok".to_vec())
            );
            assert_eq!(test("printf ok; exit 1", b"", normal), None);
            assert_eq!(test("printf '%0257d' 0", b"", normal), None);
            // A child that never reads must not block the parent writing its input.
            assert_eq!(
                test("exec sleep 5", &[0; 1024 * 1024], Duration::from_millis(50)),
                None
            );
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::analyzer::lean_guard::LEAN_BIN;
    use crate::analyzer::lean_guard::protocol::{Goal, Obligation, Outcome, Predicate, VERSION};
    use efct_protocol::SourceSpan;

    fn request(goal: Goal) -> Request {
        let span = SourceSpan {
            start_line: 1,
            start_utf8_byte: 0,
            end_line: 1,
            end_utf8_byte: 1,
        };
        Request::new(&Obligation {
            version: VERSION,
            source_sha256: &"1".repeat(64),
            function_span: span,
            symbols: &[],
            assumptions: &[],
            target: &Predicate { span, goal },
        })
        .unwrap()
    }

    #[test]
    fn embeds_ast_strings_without_closing_the_lean_literal() {
        assert_eq!(
            ast_literal(r#"{"name":"ordinary"}"#).as_deref(),
            Some(r##"r#"{"name":"ordinary"}"#"##)
        );
        let quoted = concat!("\"", "#");
        let expected = format!("r##\"{quoted}\"##");
        assert_eq!(ast_literal(quoted), Some(expected));
        assert!(ast_literal(&format!("\"{}", "#".repeat(8))).is_none());
    }

    #[test]
    fn rejects_invalid_compiler_paths_and_literal_delimiters() {
        let request = request(Goal::Constant(true));
        assert!(check("lean", &request, Duration::from_secs(5)).is_none());
        assert!(check("/dev/null/lean", &request, Duration::from_secs(5)).is_none());
        assert!(
            lean_literal(&Request {
                payload: "\"#".to_owned(),
                sha256: request.sha256,
            })
            .is_none()
        );
    }

    #[test]
    fn real_lean_checks_the_decoded_goal_and_transitive_axioms() {
        let Some(bin) = LEAN_BIN else {
            return;
        };
        let limit = Duration::from_secs(5);
        let good = request(Goal::Constant(true));
        let negative = request(Goal::Constant(false));
        assert_eq!(
            check(bin, &good, limit).map(|reply| reply.outcome),
            Some(Outcome::ProvedTrue)
        );
        assert_eq!(
            check(bin, &negative, limit).map(|reply| reply.outcome),
            Some(Outcome::ProvedFalse)
        );

        let payload = lean_literal(&negative).unwrap();
        let wrong_goal = "
def efct_expected : Prop := True ∨ False ∨ True
theorem efct_guard : efct_expected := Or.inl True.intro
";
        assert!(audit(bin, &negative, &payload, wrong_goal, limit).is_none());

        let forged = format!(
            "
def efct_expected : Prop := efct_obligation {payload}
axiom supplied : False
theorem efct_guard : efct_expected := Or.inl supplied
"
        );
        assert!(audit(bin, &negative, &payload, &forged, limit).is_none());
    }
}
