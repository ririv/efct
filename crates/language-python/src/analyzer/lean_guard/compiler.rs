use std::time::Duration;

#[cfg(unix)]
use std::path::Path;

use super::protocol::Request;

#[cfg(unix)]
const AST_CHECKER: &str = concat!(include_str!("prelude.lean"), include_str!("ast.lean"));

#[cfg(unix)]
const AST_SIMP_RULES: &str = include_str!("ast_simp_rules.lean");

#[cfg(unix)]
const AST_SIMPROCS: &str = "Int.reduceEq, Int.reduceLT, Int.reduceLE, Int.reduceAdd, Nat.reduceEqDiff, Nat.reduceLT, Nat.reduceSub, Nat.reduceAdd, String.reduceBEq";

#[cfg(unix)]
const AST_PROOF: &str = "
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
      | apply EfctAst.completedRecursionPrefix <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedRecursionPrefixBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedRecursionPrefixRaises <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedRecursionPrefixAttempt <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedLoopBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedFoldBind <;> intros <;> (try efct_ast_simplify)
      | apply EfctAst.completedIterationBind <;> intros
      | apply EfctAst.completedIterationAttempt <;> intros
      | split <;> (try simp only [Decidable.not_not] at *) <;>
        (first | rfl | (try simp only [EfctAst.completedOk, EfctAst.completedError, EfctAst.prefixSafeOk, EfctAst.prefixSafeDiverged, if_pos, if_neg, *]))
      | solve_by_elim
      | rfl
      | contradiction
      | omega
      | efct_squares; omega
";

#[derive(Default)]
pub(super) struct AstCompiler {
    #[cfg(all(unix, efct_precompiled_ast))]
    checker: std::cell::OnceCell<Option<precompiled::Checker>>,
}

impl AstCompiler {
    #[cfg(unix)]
    pub(super) fn check(&self, bin: &str, request: &Request, remaining: Duration) -> Option<()> {
        if request.payload.len() > 2 * crate::MAX_LEAN_AST_BYTES + 4096 {
            return None;
        }
        let payload = ast_literal(&request.payload)?;
        let digest = &request.sha256;
        let proof = format!(
            "def efct_ast_program : EfctAst.Term := efct_decode_ast {payload}\n{AST_PROOF}\nefct_audit_ast {payload} \"{digest}\"\n"
        );
        self.check_proof(bin, request, &proof, remaining)
    }

    #[cfg(unix)]
    fn check_proof(
        &self,
        bin: &str,
        request: &Request,
        proof: &str,
        remaining: Duration,
    ) -> Option<()> {
        #[cfg(efct_precompiled_ast)]
        if let Some(checker) = self.checker.get_or_init(precompiled::Checker::stage) {
            let imports = "import EfctAst\nset_option warningAsError true\nset_option Elab.async false\nset_option maxHeartbeats 100000\n";
            let simplifier = ast_simplifier("efct_ast_simps");
            return run(
                bin,
                request,
                &format!("{imports}{simplifier}{proof}"),
                remaining.min(Duration::from_secs(20)),
                Some(checker.path()),
            );
        }
        let rules = AST_SIMP_RULES
            .strip_prefix("attribute [efct_ast_simps]\n")?
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(", ");
        let simplifier = ast_simplifier(&rules);
        run(
            bin,
            request,
            &format!("{AST_CHECKER}\n{simplifier}{proof}"),
            remaining.min(Duration::from_secs(20)),
            None,
        )
    }

    #[cfg(not(unix))]
    pub(super) fn check(&self, _bin: &str, _request: &Request, _remaining: Duration) -> Option<()> {
        None
    }
}

#[cfg(unix)]
fn ast_simplifier(rules: &str) -> String {
    format!(
        "macro \"efct_ast_simplify\" : tactic => `(tactic| simp only [{rules}, {AST_SIMPROCS}])\n"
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
fn run(
    bin: &str,
    request: &Request,
    source: &str,
    remaining: Duration,
    import_path: Option<&Path>,
) -> Option<()> {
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

#[cfg(all(unix, efct_precompiled_ast))]
mod precompiled {
    use std::fs::{self, DirBuilder, File};
    use std::io::Read;
    use std::os::unix::fs::DirBuilderExt;
    use std::path::{Path, PathBuf};

    const MODULE: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/EfctAst.olean"));
    const SIMP_REGISTRY: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/EfctAstSimp.olean"));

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
            fs::write(checker.0.join("EfctAstSimp.olean"), SIMP_REGISTRY).ok()?;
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
    use crate::EXPERIMENTAL_LEAN_BIN;
    use crate::analyzer::lean_guard::protocol::{AST_VERSION, AstObligation};
    use efct_protocol::SourceSpan;
    use serde_json::json;

    fn literal_return_request() -> Request {
        let span = SourceSpan {
            start_line: 1,
            start_utf8_byte: 0,
            end_line: 2,
            end_utf8_byte: 12,
        };
        let ast = json!({
            "protocol_version": 1,
            "language": {
                "kind": "python",
                "implementation": "cpython",
                "version": [3, 13, 5],
                "root": {"kind": "module", "items": [{
                    "kind": "function", "name": "calculate", "span": span,
                    "parameters": {
                        "defaults": [], "keyword_defaults": [], "keyword_only": [],
                        "keyword_variadic": null, "positional": [], "positional_only": [],
                        "variable": null
                    },
                    "returns": {"kind": "name", "context": "load", "identifier": "int"},
                    "body": [{"kind": "return", "value": {
                        "kind": "constant", "value": {"kind": "int", "value": "1"}
                    }}],
                    "type_parameters": [], "decorators": [], "type_comment": null
                }]}
            }
        })
        .to_string();
        Request::new(&AstObligation {
            version: AST_VERSION,
            function_span: span,
            module_initializer: false,
            module: "__single__",
            ast: Some(&ast),
            project_sources: None,
            builtin_len: true,
            builtin_sum: true,
            builtin_str: true,
            builtin_print: true,
            builtin_frozen_set: true,
            builtin_range: true,
            builtin_exceptions: true,
            allowed_external: &[],
            allowed_effect_variables: &[],
            allow_divergence: false,
            recursion_prefix: false,
            allowed_raises: &[],
            allowed_group_leaves: &[],
            registered_symbols: &[],
            api_operations: &[],
            registered_operations: &[],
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
    fn rejects_invalid_compiler_paths() {
        let checker = AstCompiler::default();
        let request = literal_return_request();
        for path in ["lean", "/dev/null/lean"] {
            assert!(
                checker
                    .check(path, &request, Duration::from_secs(5))
                    .is_none()
            );
        }
    }

    #[test]
    fn real_lean_checks_the_decoded_ast_and_transitive_axioms() {
        let Some(bin) = EXPERIMENTAL_LEAN_BIN else {
            return;
        };
        let checker = AstCompiler::default();
        let request = literal_return_request();
        let limit = Duration::from_secs(20);
        assert!(checker.check(bin, &request, limit).is_some());

        let payload = ast_literal(&request.payload).unwrap();
        let digest = &request.sha256;
        let wrong_goal = "theorem efct_ast_total : True := True.intro";
        let supplied_axiom = format!(
            "axiom supplied : EfctAst.Total (efct_decode_ast {payload})\n\
             theorem efct_ast_total : EfctAst.Total (efct_decode_ast {payload}) := supplied"
        );
        for theorem in [wrong_goal, &supplied_axiom] {
            let proof = format!("{theorem}\nefct_audit_ast {payload} \"{digest}\"\n");
            assert!(checker.check_proof(bin, &request, &proof, limit).is_none());
        }
    }
}
