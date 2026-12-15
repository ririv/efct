use std::path::PathBuf;
use std::process::Command;
use std::{env, fs};

fn main() {
    const PRELUDE: &str = "src/analyzer/lean_guard/prelude.lean";
    const EVALUATOR: &str = "src/analyzer/lean_guard/ast.lean";
    const SIMP_REGISTRY: &str = "src/analyzer/lean_guard/ast_simp_registry.lean";
    const SIMP_RULES: &str = "src/analyzer/lean_guard/ast_simp_rules.lean";
    for source in [PRELUDE, EVALUATOR, SIMP_REGISTRY, SIMP_RULES] {
        println!("cargo:rerun-if-changed={source}");
    }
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
        "import EfctAstSimp\n",
        include_str!("src/analyzer/lean_guard/prelude.lean"),
        include_str!("src/analyzer/lean_guard/ast.lean"),
        include_str!("src/analyzer/lean_guard/ast_simp_rules.lean"),
    ]
    .concat();
    fs::write(
        out.join("EfctAstSimp.lean"),
        include_str!("src/analyzer/lean_guard/ast_simp_registry.lean"),
    )
    .expect("write the Lean simplification registry to OUT_DIR");
    fs::write(out.join("EfctAst.lean"), source).expect("write the Lean checker to OUT_DIR");
    let compile = |module: &str| {
        Command::new(&lean)
            .current_dir(&out)
            .env_clear()
            .env("LEAN_PATH", &out)
            .args(["-j", "1", "-M", "2048", "-o"])
            .arg(format!("{module}.olean"))
            .arg(format!("{module}.lean"))
            .output()
            .is_ok_and(|result| result.status.success())
    };
    if compile("EfctAstSimp") && compile("EfctAst") {
        println!("cargo:rustc-cfg=efct_precompiled_ast");
    } else {
        println!("cargo:warning=Could not precompile the Lean AST checker");
    }
}
