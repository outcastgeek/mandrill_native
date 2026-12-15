//! Source inventory guard for the no-magic-values requirement.
//!
//! A semantic review is still required: AST inspection cannot justify a policy.
//! These checks make new fixed numeric values and unreviewed string-expression
//! sites visible, including literals emitted inside `quote` / `quote_spanned` inputs.
use proc_macro2::{TokenStream, TokenTree};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use syn::visit::Visit;

/// Syntax visitor collecting unreviewed numeric and string-literal policy sites.
struct Audit {
    /// Relative source-file identity attached to each reported policy site.
    file: PathBuf,
    /// Current enclosing item identity used to locate a literal's semantic owner.
    item: Vec<String>,
    /// Collected policy sites requiring semantic inventory review.
    violations: Vec<String>,
}

impl Audit {
    /// Record numeric and string literals with their source identity and context.
    fn literal(&mut self, literal: &syn::Lit) {
        let presentation = matches!(
            (self.file.to_str(), self.item.last().map(String::as_str)),
            // Exhaustive typed defect conditions select human diagnostics.
            (Some("effect/src/defect.rs"), Some("message"))
            // UnsupportedSyntax AST conditions select compiler diagnostics.
            | (Some("effect_macros/src/parse.rs"), Some("at"))
            // Console renders the supplied message; it selects no policy.
            | (Some("effect/src/console.rs"), Some("write"))
            // A hygienic identifier is derived at compile time from an AST ordinal.
            | (Some("effect_macros/src/async_expand.rs"), Some("checkpoint"))
            // Cargo package identity used for dependency-alias resolution.
            | (Some("effect_macros/src/expand.rs"), Some("EFFECT_PACKAGE_NAME"))
        );
        let presentation = presentation
            || match (self.file.to_str(), literal) {
                (Some("crates/effect_app/src/main.rs"), syn::Lit::Str(value)) => matches!(
                    value.value().as_str(),
                    "Input, output, and staging paths must be distinct" | "{diagnostic:?}"
                ),
                (Some("crates/effect_app/src/lib.rs"), syn::Lit::Str(value)) => matches!(
                    value.value().as_str(),
                    "{sum}"
                        | "sum={} input_bytes={}"
                        | "{error:?}"
                        | "{defect:?}"
                        | "cleanup failed after {primary}: {failures:?}"
                ),
                _ => false,
            };
        match literal {
            syn::Lit::Int(value) => self.violations.push(format!(
                "{}: fixed integer {value} needs a documented contract and inventory review",
                self.file.display()
            )),
            syn::Lit::Float(value) => self.violations.push(format!(
                "{}: fixed float {value} needs a documented contract and inventory review",
                self.file.display()
            )),
            syn::Lit::Str(value) if !presentation => self.violations.push(format!(
                "{}: unreviewed string expression {:?}",
                self.file.display(),
                value.value()
            )),
            syn::Lit::Str(_) | syn::Lit::Bool(_) => {}
            syn::Lit::ByteStr(_)
            | syn::Lit::CStr(_)
            | syn::Lit::Byte(_)
            | syn::Lit::Char(_)
            | syn::Lit::Verbatim(_) => self.violations.push(format!(
                "{}: this literal form needs an inventory review",
                self.file.display()
            )),
            _ => self.violations.push(format!(
                "{}: an unrecognized dependency literal form needs an inventory review",
                self.file.display()
            )),
        }
    }

    /// Recursively inspect macro tokens so emitted literals remain visible to the policy audit.
    fn tokens(&mut self, stream: TokenStream) {
        for token in stream {
            match token {
                TokenTree::Group(group) => self.tokens(group.stream()),
                TokenTree::Literal(literal) => {
                    if let Ok(literal) = syn::parse2::<syn::Lit>(TokenTree::Literal(literal).into())
                    {
                        self.literal(&literal);
                    }
                }
                TokenTree::Ident(_) | TokenTree::Punct(_) => {}
            }
        }
    }
}

/// Recognize attributes excluding a declaration from production-source policy checks.
fn is_test_only(attributes: &[syn::Attribute]) -> bool {
    attributes.iter().any(|attribute| {
        attribute.path().is_ident("cfg")
            && attribute
                .parse_args::<syn::Ident>()
                .is_ok_and(|condition| condition == "test")
    })
}

impl<'ast> Visit<'ast> for Audit {
    /// Traverse production modules while excluding explicitly test-only modules.
    fn visit_item_mod(&mut self, item: &'ast syn::ItemMod) {
        if is_test_only(&item.attrs) {
            return;
        }
        syn::visit::visit_item_mod(self, item);
    }

    /// Inspect attribute syntax for literals relevant to the source inventory.
    fn visit_attribute(&mut self, _: &'ast syn::Attribute) {
        // Rust compiler metadata (documentation, module paths, and must_use
        // diagnostics) is covered by the written inventory, not policy values.
    }

    /// Track the enclosing function while auditing its production syntax.
    fn visit_item_fn(&mut self, function: &'ast syn::ItemFn) {
        self.item.push(function.sig.ident.to_string());
        syn::visit::visit_item_fn(self, function);
        let _ = self.item.pop();
    }

    /// Track an implementation method while auditing its production syntax.
    fn visit_impl_item_fn(&mut self, function: &'ast syn::ImplItemFn) {
        self.item.push(function.sig.ident.to_string());
        syn::visit::visit_impl_item_fn(self, function);
        let _ = self.item.pop();
    }

    /// Track a constant's identity while inspecting its literal policy sites.
    fn visit_item_const(&mut self, item: &'ast syn::ItemConst) {
        self.item.push(item.ident.to_string());
        syn::visit::visit_item_const(self, item);
        let _ = self.item.pop();
    }

    /// Collect literal expressions encountered by the production syntax visitor.
    fn visit_expr_lit(&mut self, expr: &'ast syn::ExprLit) {
        self.literal(&expr.lit);
    }

    /// Inspect call expressions for policy-sensitive constructor arguments.
    fn visit_expr_call(&mut self, expr: &'ast syn::ExprCall) {
        if let syn::Expr::Path(path) = expr.func.as_ref() {
            let mut segments = path.path.segments.iter().rev();
            if segments
                .next()
                .is_some_and(|segment| segment.ident == "new")
                && segments
                    .next()
                    .is_some_and(|segment| segment.ident == "Defect")
            {
                self.violations.push(format!(
                    "{}: a library-generated defect needs a typed identity",
                    self.file.display()
                ));
            }
        }
        syn::visit::visit_expr_call(self, expr);
    }

    /// Inspect macro token trees, including literals emitted through quote invocations.
    fn visit_macro(&mut self, invocation: &'ast syn::Macro) {
        if invocation.path.is_ident("include_str") {
            // A source-file inclusion is a Rust build contract. The inventory
            // records lib.rs including the checked-in README as crate docs.
            return;
        }
        self.tokens(invocation.tokens.clone());
    }
}

/// Collect Rust source paths participating in the production policy inventory.
fn source_files(root: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut sources = Vec::new();
    for entry in std::fs::read_dir(root)? {
        let path = entry?.path();
        if path.is_dir() {
            sources.extend(source_files(&path)?);
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            sources.push(path);
        }
    }
    sources.sort();
    Ok(sources)
}

/// Parse and inspect source text, returning its policy-site inventory.
fn audit(file: PathBuf, source: &str) -> syn::Result<Vec<String>> {
    let syntax = syn::parse_file(source)?;
    if is_test_only(&syntax.attrs) {
        return Ok(Vec::new());
    }
    Ok(audit_syntax(file, &syntax))
}

/// Inspect an already parsed Rust source file for policy-sensitive literal sites.
fn audit_syntax(file: PathBuf, syntax: &syn::File) -> Vec<String> {
    let mut audit = Audit {
        file,
        item: Vec::new(),
        violations: Vec::new(),
    };
    audit.visit_file(syntax);
    audit.violations
}

/// Record external modules with the configuration of their declaring item.
fn module_uses(
    items: &[syn::Item],
    relative: &Path,
    directory: &Path,
    include_directory: &Path,
    test_only: bool,
    uses: &mut BTreeMap<PathBuf, Vec<(PathBuf, bool)>>,
) {
    for item in items {
        let syn::Item::Mod(module) = item else {
            continue;
        };
        let test_only = test_only || is_test_only(&module.attrs);
        let name = module.ident.to_string();
        if let Some((_, items)) = &module.content {
            module_uses(
                items,
                relative,
                &directory.join(&name),
                &include_directory.join(&name),
                test_only,
                uses,
            );
            continue;
        }

        let custom_path = module.attrs.iter().find_map(|attribute| {
            if !attribute.path().is_ident("path") {
                return None;
            }
            let syn::Meta::NameValue(value) = &attribute.meta else {
                return None;
            };
            let syn::Expr::Lit(value) = &value.value else {
                return None;
            };
            let syn::Lit::Str(path) = &value.lit else {
                return None;
            };
            Some(include_directory.join(path.value()))
        });
        let targets = custom_path.map_or_else(
            || {
                [
                    Some(directory.join(&name).with_extension("rs")),
                    Some(directory.join(&name).join("mod.rs")),
                ]
            },
            |target| [Some(target), None],
        );
        for path in targets.into_iter().flatten() {
            if let Ok(path) = path.canonicalize() {
                uses.entry(path)
                    .or_default()
                    .push((relative.to_owned(), test_only));
            }
        }
    }
}

/// Collect policy sites from production sources across the audited crates.
fn audit_crate_sources(
    root: &Path,
    display_root: &Path,
) -> Result<Vec<String>, Box<dyn std::error::Error>> {
    let mut uses = BTreeMap::new();
    let mut files = Vec::new();
    for source in source_files(root)? {
        let body = std::fs::read_to_string(&source)?;
        let syntax = syn::parse_file(&body)?;
        let parent = source.parent().ok_or("missing source directory")?;
        let directory = match source.file_name().and_then(|name| name.to_str()) {
            Some("lib.rs" | "main.rs" | "mod.rs") => parent.to_owned(),
            _ if parent == root.join("bin") => parent.to_owned(),
            _ => parent.join(source.file_stem().ok_or("missing source filename")?),
        };
        let identity = source.canonicalize()?;
        let test_only = is_test_only(&syntax.attrs);
        module_uses(
            &syntax.items,
            &identity,
            &directory,
            parent,
            test_only,
            &mut uses,
        );
        if !test_only {
            let display = source.strip_prefix(display_root)?.to_owned();
            files.push((identity, audit_syntax(display, &syntax)));
        }
    }

    // Standalone files are still audited. Exclude an external module only
    // when every declaration places it under cfg(test), directly or through
    // a module already proven to be test-only.
    let mut excluded = BTreeSet::new();
    loop {
        let previous_count = excluded.len();
        for (path, declarations) in &uses {
            if declarations
                .iter()
                .all(|(parent, test_only)| *test_only || excluded.contains(parent))
            {
                excluded.insert(path.clone());
            }
        }
        if excluded.len() == previous_count {
            break;
        }
    }

    let mut violations = Vec::new();
    for (identity, literals) in files {
        if !excluded.contains(&identity) {
            violations.extend(literals);
        }
    }
    Ok(violations)
}

/// Require production literal sites to match the reviewed semantic inventory exactly.
#[test]
fn production_literals_match_the_reviewed_semantic_inventory()
-> Result<(), Box<dyn std::error::Error>> {
    let crates = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .ok_or("macro crate has no parent")?;
    let mut violations = Vec::new();
    for package in [
        "effect",
        "effect_macros",
        "effect_tokio",
        "effect_rayon",
        "effect_native_runtime",
        "effect_tracing",
    ] {
        violations.extend(audit_crate_sources(
            &crates.join(package).join("src"),
            crates,
        )?);
    }
    let workspace = crates.parent().ok_or("crates has no workspace parent")?;
    violations.extend(audit_crate_sources(
        &workspace.join("crates/effect_app/src"),
        workspace,
    )?);
    violations.sort();
    let mut reviewed = include_str!("source_policy_inventory.txt")
        .lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(str::to_owned)
        .collect::<Vec<_>>();
    reviewed.sort();
    if violations != reviewed {
        let mut additions = violations.clone();
        let mut removals = reviewed.clone();
        for entry in &reviewed {
            if let Some(index) = additions.iter().position(|candidate| candidate == entry) {
                additions.remove(index);
            }
        }
        for entry in &violations {
            if let Some(index) = removals.iter().position(|candidate| candidate == entry) {
                removals.remove(index);
            }
        }
        assert!(
            additions.is_empty() && removals.is_empty(),
            "production literals changed; review the inventory: added {additions:#?}; removed {removals:#?}"
        );
    }
    Ok(())
}

/// Verify the audit sees constants, generated token literals and stable string identities.
#[test]
fn the_inventory_guard_detects_constants_generated_literals_and_string_identities()
-> syn::Result<()> {
    // Regression fixtures intentionally reproduce the removed arbitrary budget
    // and the string-only defect pattern; none is executed or emitted to users.
    for source in [
        "const UNJUSTIFIED_QUANTUM: usize = 256;",
        "fn expansion() { quote!(step(256)); }",
        "fn dispatch() { let state = \"closed\"; }",
        "fn failure() { Defect::new(reason); }",
    ] {
        assert_ne!(
            audit(PathBuf::from("effect/src/regression.rs"), source)?,
            [] as [String; 0]
        );
    }

    // A production alias keeps the same physical file in the inventory even
    // when another declaration imports it under cfg(test).
    let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let owner = directory.join("inventory-regression.rs");
    let declarations = syn::parse_file(
        r#"
        #[cfg(test)]
        #[path = "source_policy.rs"]
        mod test_alias;
        #[path = "source_policy.rs"]
        mod production_alias;
        "#,
    )?;
    let mut uses = BTreeMap::new();
    module_uses(
        &declarations.items,
        &owner,
        &directory,
        &directory,
        false,
        &mut uses,
    );
    let target = directory
        .join("source_policy.rs")
        .canonicalize()
        .map_err(|error| syn::Error::new(proc_macro2::Span::call_site(), error))?;
    assert_eq!(
        uses.get(&target),
        Some(&vec![(owner.clone(), true), (owner, false)])
    );
    Ok(())
}
