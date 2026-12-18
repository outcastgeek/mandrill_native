//! Compile-fail verification suite (zero external `trybuild` dependency; zero nested Cargo locks).
//!
//! Invokes `rustc` directly against the already-compiled `target/.../deps` artifacts to verify:
//! 1. Void HTML elements (`<br>`, `<img>`, etc.) reject children at compile time (both `html!` and typed API).
//! 2. Controlled `<textarea>` rejects child elements at compile time.
//! 3. Inline `<script>` without `src` rejects raw bodies at compile time.
//! 4. `#[html_component]` enforces required props (typestate) and childless components at compile time.
//! 5. Mixing progressive directives (`@flush`) and `@boundary` fails at compile time.
//! 6. Capability-gated `HtmlBuilder<CAPS>` rejects missing capabilities and widening via `narrow::<SUB>()`.
//! 7. `effect-dsl-lint` accepts `html!` + `#[html_component]` + `html_attrs!` and rejects direct `Effect::sync` bypass.

use std::error::Error;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

fn artifact_dirs() -> Result<(PathBuf, Vec<PathBuf>), Box<dyn Error>> {
    let exe = std::env::current_exe()?;
    let exe_dir = exe.parent().ok_or("test executable has no parent directory")?;

    // Cargo `-Z build-dir-new-layout`: `<target>/<profile>/build/<pkg>/<hash>/out/<test>`
    if let Some(build_dir) = exe_dir.ancestors().find(|p| {
        p.file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|name| name == "build")
    }) {
        let mut dep_dirs = Vec::new();
        for pkg_entry in fs::read_dir(build_dir)?.filter_map(Result::ok) {
            let pkg_path = pkg_entry.path();
            if !pkg_path.is_dir() {
                continue;
            }
            for hash_entry in fs::read_dir(&pkg_path)?.filter_map(Result::ok) {
                let out_dir = hash_entry.path().join("out");
                if out_dir.is_dir() {
                    let has_lib = fs::read_dir(&out_dir)
                        .ok()
                        .into_iter()
                        .flatten()
                        .filter_map(Result::ok)
                        .any(|f| {
                            f.path().extension().and_then(|e| e.to_str()).is_some_and(|ext| {
                                ext.eq_ignore_ascii_case("rlib")
                                    || ext.eq_ignore_ascii_case("dylib")
                                    || ext.eq_ignore_ascii_case("so")
                            })
                        });
                    if has_lib {
                        dep_dirs.push(out_dir);
                    }
                }
            }
        }
        return Ok((build_dir.to_path_buf(), dep_dirs));
    }

    // Classic Cargo layout: `<target>/<profile>/deps`
    Ok((exe_dir.to_path_buf(), vec![exe_dir.to_path_buf()]))
}

fn find_effect_html_rlib(root: &Path, dep_dirs: &[PathBuf]) -> Result<PathBuf, Box<dyn Error>> {
    let mut matches = Vec::new();
    for dir in dep_dirs {
        for entry in fs::read_dir(dir)?.filter_map(Result::ok) {
            let path = entry.path();
            if path.file_name().and_then(|n| n.to_str()).is_some_and(|name| {
                name.starts_with("libeffect_html-")
                    && Path::new(name)
                        .extension()
                        .is_some_and(|ext| ext.eq_ignore_ascii_case("rlib"))
            }) {
                matches.push(path);
            }
        }
    }
    matches.sort_by_key(|p| fs::metadata(p).and_then(|m| m.modified()).ok());
    matches
        .pop()
        .ok_or_else(|| format!("could not locate libeffect_html-*.rlib under {}", root.display()).into())
}

fn run_rustc_check(
    name: &str,
    source: &str,
    use_dsl_lint: bool,
) -> Result<(bool, String), Box<dyn Error>> {
    let (artifact_root, dep_dirs) = artifact_dirs()?;
    let effect_html_rlib = find_effect_html_rlib(&artifact_root, &dep_dirs)?;
    let scratch = std::env::temp_dir().join(format!(
        "effect_html_cf_{}_{}_{}",
        name,
        std::process::id(),
        if use_dsl_lint { "lint" } else { "rustc" }
    ));
    let _ = fs::create_dir_all(&scratch);
    let src_path = scratch.join("case.rs");
    fs::write(&src_path, source)?;

    let rustc = std::env::var("RUSTC").unwrap_or_else(|_| "rustc".to_owned());
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let workspace_root = manifest_dir
        .parent()
        .and_then(Path::parent)
        .ok_or("could not resolve workspace root")?;

    let mut cmd = if use_dsl_lint {
        let lint_bin = workspace_root.join("tools/effect-dsl-lints/target/debug/effect-dsl-lint");
        let mut c = Command::new(lint_bin);
        c.arg(&rustc);
        c.env("CARGO_MANIFEST_DIR", &manifest_dir);
        c
    } else {
        Command::new(&rustc)
    };

    cmd.arg("--edition=2024")
        .arg("--crate-type=lib")
        .arg("--emit=metadata")
        .arg("--out-dir")
        .arg(&scratch)
        .arg("--extern")
        .arg(format!("effect_html={}", effect_html_rlib.display()));
    for dir in &dep_dirs {
        cmd.arg("-L").arg(format!("dependency={}", dir.display()));
    }
    let output = cmd.arg(&src_path).output()?;

    let _ = fs::remove_dir_all(&scratch);
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    Ok((output.status.success(), stderr))
}

#[test]
fn void_element_rejects_children_in_macro_and_typed_api() -> Result<(), Box<dyn Error>> {
    let (ok_macro, err_macro) = run_rustc_check(
        "void_macro",
        r#"
use effect_html::html;
pub fn bad() {
    let _ = html! { br { "illegal" } };
}
"#,
        false,
    )?;
    assert!(!ok_macro, "void macro with children unexpectedly compiled");
    assert!(
        err_macro.contains("void HTML element '<br>' cannot have children"),
        "unexpected stderr:\n{err_macro}"
    );

    let (ok_typed, err_typed) = run_rustc_check(
        "void_typed",
        r#"
use effect_html::tags::br;
pub fn bad() {
    let _ = br().child("illegal");
}
"#,
        false,
    )?;
    assert!(!ok_typed, "VoidElement::child unexpectedly compiled");
    assert!(
        err_typed.contains("no method named `child`"),
        "unexpected stderr:\n{err_typed}"
    );
    Ok(())
}

#[test]
fn textarea_and_inline_script_reject_unsafe_bodies_at_compile_time() -> Result<(), Box<dyn Error>> {
    let (ok_macro, err_macro) = run_rustc_check(
        "textarea_macro",
        r#"
use effect_html::html;
pub fn bad() {
    let _ = html! { textarea name="bio" { div { "no" } } };
}
"#,
        false,
    )?;
    assert!(!ok_macro, "textarea with child element unexpectedly compiled");
    assert!(
        err_macro.contains("<textarea> cannot contain child elements"),
        "unexpected stderr:\n{err_macro}"
    );

    let (ok_script, err_script) = run_rustc_check(
        "inline_script_macro",
        r#"
use effect_html::html;
pub fn bad() {
    let _ = html! { script { "alert(1)" } };
}
"#,
        false,
    )?;
    assert!(!ok_script, "inline <script> unexpectedly compiled");
    assert!(
        err_script.contains("inline `<script>`"),
        "unexpected stderr:\n{err_script}"
    );
    Ok(())
}

#[test]
fn html_component_enforces_required_props_and_childless_components_at_compile_time()
-> Result<(), Box<dyn Error>> {
    let (ok_missing, err_missing) = run_rustc_check(
        "comp_missing_prop",
        r#"
use effect_html::{HtmlNode, HtmlRef, html, html_component};

#[html_component]
fn Card<'a>(heading: &'a str, children: HtmlRef<'a>) -> impl HtmlNode + 'a {
    html! { section { h2 { (heading) } (children) } }
}

pub fn bad() {
    let _ = html! { Card { p { "forgot heading" } } };
}
"#,
        false,
    )?;
    assert!(
        !ok_missing,
        "Card without required `heading` unexpectedly compiled"
    );
    assert!(
        err_missing.contains("render_children") || err_missing.contains("PropMissing"),
        "unexpected stderr:\n{err_missing}"
    );

    let (ok_extra_child, err_extra_child) = run_rustc_check(
        "comp_childless",
        r#"
use effect_html::{HtmlNode, html, html_component};

#[html_component]
fn Badge<'a>(text: &'a str) -> impl HtmlNode + 'a {
    html! { span { (text) } }
}

pub fn bad() {
    let _ = html! { Badge text="ok" { "illegal child" } };
}
"#,
        false,
    )?;
    assert!(
        !ok_extra_child,
        "childless Badge with `{{ ... }}` children unexpectedly compiled"
    );
    assert!(
        err_extra_child.contains("render_children"),
        "unexpected stderr:\n{err_extra_child}"
    );
    Ok(())
}

#[test]
fn mixing_progressive_flush_and_suspense_boundary_fails_at_compile_time()
-> Result<(), Box<dyn Error>> {
    let (ok_mix, err_mix) = run_rustc_check(
        "mix_flush_boundary",
        r#"
use effect_html::html;
pub fn bad() {
    let _ = html! {
        div {
            @flush
            @boundary slot="a" load=(()) {
                ok(_) => p { "ok" }
                err(_) => p { "err" }
            }
        }
    };
}
"#,
        false,
    )?;
    assert!(!ok_mix, "mixing @flush and @boundary unexpectedly compiled");
    assert!(
        err_mix.contains("cannot mix progressive streaming directives"),
        "unexpected stderr:\n{err_mix}"
    );
    Ok(())
}

#[test]
fn html_builder_capability_gates_and_narrowing_fail_at_compile_time() -> Result<(), Box<dyn Error>> {
    let (ok_nonce, err_nonce) = run_rustc_check(
        "cap_nonce",
        r"
use effect_html::builder::inert_html;
pub fn bad() {
    let b = inert_html();
    let _ = b.csp_nonce_meta();
}
",
        false,
    )?;
    assert!(!ok_nonce, "inert_html().csp_nonce_meta() unexpectedly compiled");
    assert!(
        err_nonce.contains("HTML_CAP_NONCE"),
        "unexpected stderr:\n{err_nonce}"
    );

    let (ok_csrf, err_csrf) = run_rustc_check(
        "cap_csrf",
        r"
use effect_html::builder::inert_html;
pub fn bad() {
    let b = inert_html();
    let _ = b.csrf_hidden_input();
}
",
        false,
    )?;
    assert!(!ok_csrf, "inert_html().csrf_hidden_input() unexpectedly compiled");
    assert!(
        err_csrf.contains("HTML_CAP_CSRF"),
        "unexpected stderr:\n{err_csrf}"
    );

    let (ok_widen, err_widen) = run_rustc_check(
        "cap_widen",
        r#"
use effect_html::builder::{HTML_CAP_ALL, HtmlBuilder};
pub fn bad() {
    let b = HtmlBuilder::with_nonce("n");
    let _ = b.narrow::<HTML_CAP_ALL>();
}
"#,
        false,
    )?;
    assert!(!ok_widen, "widening narrow::<HTML_CAP_ALL>() unexpectedly compiled");
    assert!(
        err_widen.contains("cannot widen HtmlBuilder capabilities"),
        "unexpected stderr:\n{err_widen}"
    );
    Ok(())
}

#[test]
fn effect_dsl_lint_accepts_html_macros_and_rejects_manual_effect_bypass()
-> Result<(), Box<dyn Error>> {
    let (ok_valid, err_valid) = run_rustc_check(
        "dsl_lint_valid_html",
        r#"
use effect_html::{HtmlAttrs, HtmlNode, HtmlRef, html, html_attrs, html_component};

#[html_component]
pub fn Panel<'a>(title: &'a str, #[attrs] attrs: HtmlAttrs<'a>, children: HtmlRef<'a>) -> impl HtmlNode + 'a {
    let base = html_attrs! { .panel-base data-role="panel" };
    html! {
        section ..base ..attrs {
            h2 { (title) }
            (children)
        }
    }
}

pub fn page() -> impl HtmlNode {
    html! {
        Panel.featured #p1 title="Valid" {
            p { "Clean DSL" }
        }
    }
}
"#,
        true,
    )?;
    assert!(
        ok_valid,
        "valid html! / #[html_component] / html_attrs! unexpectedly failed effect-dsl-lint:\n{err_valid}"
    );

    let (ok_bypass, err_bypass) = run_rustc_check(
        "dsl_lint_manual_effect",
        r"
use effect_html::__private::effect::Effect;
pub fn bad() -> Effect<u32, (), ()> {
    Effect::sync(|| 1)
}
",
        true,
    )?;
    assert!(
        !ok_bypass,
        "manual Effect::sync call unexpectedly passed effect-dsl-lint"
    );
    assert!(
        err_bypass.contains("effect_sync!") || err_bypass.contains("manual_dsl_construction"),
        "expected effect-dsl-lint diagnostic mentioning effect_sync!, got:\n{err_bypass}"
    );
    Ok(())
}
