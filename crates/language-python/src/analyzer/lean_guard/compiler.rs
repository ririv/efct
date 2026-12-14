use std::time::Duration;

use super::StaticBoolean;

#[cfg(unix)]
const PRELUDE: &str = "import Lean.Elab.BuiltinCommand\nimport Lean.Elab.Tactic.Omega\nimport Lean.Util.CollectAxioms\nset_option warningAsError true\nset_option Elab.async false\nset_option maxHeartbeats 100000\n";

#[cfg(unix)]
const AUDIT: &str = include_str!("audit.lean");

#[cfg(unix)]
pub(super) fn check(bin: &str, theorem: &str, remaining: Duration) -> StaticBoolean {
    use std::path::Path;
    use std::process::Command;

    let bin = Path::new(bin);
    let Some(directory) = bin.parent().filter(|_| bin.is_absolute() && bin.is_file()) else {
        return StaticBoolean::Unknown;
    };
    if PRELUDE.len() + theorem.len() + AUDIT.len() > 8192 {
        return StaticBoolean::Unknown;
    }

    let mut command = Command::new(bin);
    command
        .args(["--stdin", "-j", "1", "-M", "2048"])
        .current_dir(directory)
        .env_clear();
    let source = format!("{PRELUDE}{theorem}{AUDIT}");
    match unix::exchange(
        command,
        source.as_bytes(),
        remaining.min(Duration::from_secs(5)),
    )
    .as_deref()
    {
        Some(b"efct-lean-v1:true\n") => StaticBoolean::True,
        Some(b"efct-lean-v1:false\n") => StaticBoolean::False,
        _ => StaticBoolean::Unknown,
    }
}

#[cfg(not(unix))]
pub(super) fn check(_bin: &str, _theorem: &str, _remaining: Duration) -> StaticBoolean {
    StaticBoolean::Unknown
}

#[cfg(unix)]
mod unix {
    use std::io::{self, Read, Write};
    use std::net::Shutdown;
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixStream;
    use std::process::{Child, Command, Stdio};
    use std::time::{Duration, Instant};

    const MAX_OUTPUT_BYTES: usize = 128;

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
            assert_eq!(test("printf '%0129d' 0", b"", normal), None);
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

    #[test]
    fn rejects_invalid_compiler_paths() {
        assert_eq!(
            check("lean", "", Duration::from_secs(5)),
            StaticBoolean::Unknown
        );
        assert_eq!(
            check("/dev/null/lean", "", Duration::from_secs(5)),
            StaticBoolean::Unknown
        );
    }

    #[test]
    fn real_lean_checks_the_goal_and_transitive_axioms() {
        let Some(bin) = LEAN_BIN else {
            return;
        };
        let prove = |target, proof| {
            let theorem = format!(
                "def efct_expected : Prop := {target}\ntheorem efct_guard : efct_expected := {proof}\n"
            );
            check(bin, &theorem, Duration::from_secs(5))
        };
        assert_eq!(
            prove(
                "(∀ x : Int, x + 1 > x) ∨ (∀ x : Int, ¬ (x + 1 > x))",
                "by left; intros; omega",
            ),
            StaticBoolean::True,
        );
        assert_eq!(
            prove("False ∨ True", "by right; trivial"),
            StaticBoolean::False,
        );
        assert_eq!(
            prove("False ∨ False", "by left; omega"),
            StaticBoolean::Unknown,
        );
        let unapproved_axiom = "axiom efct_unapproved : False\ndef efct_expected : Prop := False ∨ False\ntheorem efct_guard : efct_expected := Or.inl efct_unapproved\n";
        assert_eq!(
            check(bin, unapproved_axiom, Duration::from_secs(5)),
            StaticBoolean::Unknown,
        );
        let wrong_goal = "def efct_expected : Prop := False ∨ False\ntheorem efct_guard : True ∨ False := Or.inl True.intro\n";
        assert_eq!(
            check(bin, wrong_goal, Duration::from_secs(5)),
            StaticBoolean::Unknown,
        );
    }
}
