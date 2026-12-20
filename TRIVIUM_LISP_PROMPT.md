# Reusable Engineering Prompt: Domain-Adapted Language & High-Signal Craft (*The Trivium* + *Let Over Lambda*)

> **Purpose:** Copy, adapt, or attach this prompt in any future project (Common Lisp + Coalton, or any macro-capable / DSL-friendly stack) when an AI assistant or engineer begins writing noisy, expanded, low-signal code instead of adapting the language to the domain for effortless human comprehension.

---

## Reference Books to Attach / Cite Alongside This Prompt

1. **Sister Miriam Joseph (ed. Marguerite McGlinn), *The Trivium: The Liberal Arts of Logic, Grammar, and Rhetoric*** (Paul Dry Books, 2002)
   - Key chapters to anchor on:
     - **Ch. 2** (*The Nature and Function of Language*, pp. 12–46): First vs. Second vs. Zero Imposition (*the eyeglasses principle*), Logical vs. Psychological dimension, avoiding Pedantic Style, consistent denotation in technical discourse.
     - **Ch. 3** (*General Grammar*, pp. 47–70): Categorematic (substantives + attributives/verbs) vs. Syncategorematic (form-word cement), Modality/Mood, Contraction vs. Expansion (*"Contraction should characterize language addressed to adults; expansion, that addressed to children"*).
     - **Ch. 4** (*Terms, Definition, & Division*, pp. 71–89): Univocal terms, inverse law of Extension & Intension, Rules of Logical Definition, Rules of Logical Division (one basis, mutually exclusive, collectively exhaustive).
     - **Ch. 6–8** (*Propositions, Syllogism, Enthymeme, Sorites, Strict Disjunctions*, pp. 109–186): Material vs. Bare Conjunction, Enthymeme (rigorous abridgment), Sorites (flat chain of inference).
     - **Ch. 9** (*Fallacies*, pp. 187–208): Equivocation, Amphiboly, Shift of Imposition / Shift of Intention, *Secundum Quid*, Begging the Question / Tautology.
     - **Ch. 10** (*Induction & Causality*, pp. 214–215): Aristotle's Four Metaphysical Causes (Final, Formal, Efficient, Material).
     - **Ch. 11** (*Composition and Reading*, pp. 262–265): Unity, Coherence, Emphasis, Proportion of Space, vivid active verbs, cutting deadwood.
2. **Doug Hoyte, *Let Over Lambda: 50 Years of Lisp*** (HCSW/Hoytech, 2008)
   - Key chapters to anchor on:
     - **Ch. 1** (*Introduction & U-Language*, pp. 1–16): Talking *about* syntax vs. *through* syntax.
     - **Ch. 2** (*Closures / Let Over Lambda*, pp. 17–38): Lexical scope, extent, closure-oriented composition vs. heavy class ceremony.
     - **Ch. 3** (*Macro Basics*, pp. 39–74): Domain Specific Languages, `defmacro/g!` (`g!` automatic gensyms), `defmacro!` (`o!` once-only evaluation), Lisp-2 hygiene rules, Duality of Syntax.
     - **Ch. 4** (*Read Macros & Reader Security*, pp. 75–106): Reader security against untrusted input, extended lambda lists as structural schemas, conscious boundaries on custom read macros.
     - **Ch. 5** (*Programs That Program*, pp. 107–152): **Top-Down Programming** (*write ideal domain use cases BEFORE writing the macro*), macro-defining macros (`defunits`), Implicit Contexts, `macrolet` code-walking discipline.
     - **Ch. 6** (*Anaphoric & Pandoric Macros*, pp. 153–206): Controlled domain anaphora vs. accidental capture, sub-lexical scope, and where static type systems / effect systems replace mutable pandoric closures.
     - **Ch. 7** (*Macro Efficiency Topics*, pp. 207–284): Macros as compilers, compile-time code generation, zero-overhead abstractions.
     - **Ch. 8** (*Lisp Moving Forth Moving Lisp*, pp. 285–339): **Duality of Syntax, Defined** (*programming is about changing programs; design abstractions so evolving A into B requires minimal localized edits*).

---

## Copy-Pasteable Prompt (Exact Formulation)

```text
Stop and reassess how you are using the language across the ENTIRE codebase (both libraries and applications — not just one file or example).

Remarks:

1. The core problem is HOW you use the language. You are writing code just to make the compiler accept it, when the #1 engineering priority is HUMAN UNDERSTANDING. The signal-to-noise ratio MUST be high.
   There is no acceptable reason for types, declarations, typeclass instances, FFI plumbing, and meta-ceremony to run for lines and lines and obscure everything when the actual functionality that does real domain work is only a handful of lines buried in the middle.

2. Common Lisp (and any macro/DSL-capable host language) was built to ADAPT THE LANGUAGE TO THE DOMAIN. Right now, nobody reading this code can recognize the domain. We are left with awful, long, expanded forms littered with anonymous magic numbers (512, 1024, 2048, 4096, 8192, 1048576, etc.) and incomprehensible declarations whose utility is unclear. An LLM may parse walls of ceremony effortlessly, but HUMANS ARE NOT LLM MACHINES.

3. Study BOTH of the attached reference books together before writing another line of production code:
   - Sister Miriam Joseph's *The Trivium: The Liberal Arts of Logic, Grammar, and Rhetoric* — to understand the Grammar, Logic, and Rhetoric that humans evolved over millennia to construct in order to understand our world (First vs. Second vs. Zero Imposition, Shift-of-Imposition fallacies, Categorematic vs. Syncategorematic, Contraction vs. Expansion, Enthymeme & Sorites, Univocal Terms, Logical Definition & Division, Modality, Proportion of Space, active domain verbs, and cutting deadwood).
   - Doug Hoyte's *Let Over Lambda: 50 Years of Lisp* — to understand how Common Lisp's macro system actually adapts Grammar to the domain from the top down (`defmacro!`, `g!` automatic gensyms, `o!` once-only evaluation, `defunits`, implicit contexts, controlled domain anaphora, duality of syntax, reader security, and macros-as-compilers) — harmoniously bounded by our static type system (e.g., Coalton 0.2) and runtime safety/memory/security guarantees (e.g., Rust `Effect<A, E, R>`).

Directives:

1. Before you modify any production code, create a comprehensive, authoritative engineering document at the root of the workspace explaining how to write domain-adapted code in this language/stack in light of BOTH *The Trivium* and *Let Over Lambda*.
2. Ground the document in concrete, verbatim **Before → After** examples from this actual codebase (spanning BOTH internal libraries AND consumer applications) together with clear architectural diagrams (Mermaid), explicit imposition-layer boundaries, hygiene/safety rules, a Trivium × Let Over Lambda × Static-Type synthesis matrix, and a concrete hard-gate review checklist.
3. Link to this authoritative guide from both the active implementation plan and the repository's `AGENTS.md` (or project rules file).
4. Audit the entire codebase against the guide and come back with prioritized, concrete recommendations for improving BOTH the libraries and the applications — and WAIT for my explicit instructions before editing production code.
```

---

## Quick Adaptation Checklist for Other Projects / Languages

When reusing this prompt outside `mandrill_native`:
- Replace **`Common Lisp and Coalton`** with your target host language / type system (e.g., Common Lisp + Coalton, Racket + Typed Racket, Zig comptime, Rust proc-macros, Elixir macros, etc.).
- Keep all three pillars intact:
  1. **First Imposition & Proportion of Space (≥ 80% domain signal)** — humans must look *through* the code at the domain, never *at* syntax or boilerplate.
  2. **Top-Down Grammar + Hygienic Contraction** — design the ideal human-readable surface *first*, then expand it via hygienic macros/DSLs into zero-warning, statically verified, zero-overhead code.
  3. **Zero Magic Numbers & Zero Hidden Shortcuts** — derive capacities mathematically from budgets or express domain policies in explicit compile-time units (`defunits`), and never hide security, concurrency, or error-handling authority behind silent defaults.
