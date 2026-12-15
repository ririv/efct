use std::path::PathBuf;
use std::process::Command;
use std::{env, fs};

fn main() {
    const PRELUDE: &str = "src/analyzer/lean_guard/prelude.lean";
    const EVALUATOR: &str = "src/analyzer/lean_guard/ast.lean";
    println!("cargo:rerun-if-changed={PRELUDE}");
    println!("cargo:rerun-if-changed={EVALUATOR}");
    println!("cargo:rerun-if-env-changed=EFCT_EXPERIMENTAL_LEAN_BIN");
    println!("cargo:rustc-check-cfg=cfg(efct_precompiled_ast)");

    let Some(lean) = env::var_os("EFCT_EXPERIMENTAL_LEAN_BIN").map(PathBuf::from) else {
        return;
    };
    if env::var_os("CARGO_CFG_UNIX").is_none() || !lean.is_absolute() || !lean.is_file() {
        return;
    }
    println!("cargo:rerun-if-changed={}", lean.display());
    let out = PathBuf::from(env::var_os("OUT_DIR").expect("Cargo provides OUT_DIR"));
    let source = [
        include_str!("src/analyzer/lean_guard/prelude.lean"),
        include_str!("src/analyzer/lean_guard/ast.lean"),
    ]
    .concat();
    fs::write(out.join("EfctAst.lean"), source).expect("write the Lean checker to OUT_DIR");
    let result = Command::new(lean)
        .current_dir(out)
        .env_clear()
        .args([
            "-j",
            "1",
            "-M",
            "2048",
            "-o",
            "EfctAst.olean",
            "EfctAst.lean",
        ])
        .output();
    if result.is_ok_and(|result| result.status.success()) {
        println!("cargo:rustc-cfg=efct_precompiled_ast");
    } else {
        println!("cargo:warning=Could not precompile the Lean AST checker");
    }
}
