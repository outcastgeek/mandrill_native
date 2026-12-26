# Writing Clear, Scalable Common Lisp & Coalton: *The Trivium*, *Clojure's Immutable Data-Driven Functional Style*, and *Let Over Lambda*

> **A Universal, Project-Agnostic Engineering Guide for Common Lisp + Coalton**  
> Synthesizing three complementary disciplines:
> 1. **Sister Miriam Joseph's *The Trivium: The Liberal Arts of Logic, Grammar, and Rhetoric*** (Paul Dry Books, 2002) — *Clarity, Meaning, Univocal Terms, and Logical Rigor*
> 2. **Clojure's Immutable Data-Driven & Functional Discipline** (Rich Hickey's *Simple Made Easy* / *The Value of Values* & Alan Perlis's *"100 functions on 1 data structure"*) — *The Structural Remedy Against Grammar Explosion*
> 3. **Doug Hoyte's *Let Over Lambda: 50 Years of Lisp*** (HCSW/Hoytech, 2008) — *Hygienic, Zero-Overhead Macro Compilation into Statically Typed Coalton*

---

## 1. Core Thesis: The Three-Pillar Triad (And Why Two Pillars Alone Fail)

Combining **Common Lisp (SBCL)** with **Coalton** (Hindley-Milner static typing, algebraic data types, typeclasses, and monomorphized native compilation) offers something rare: **static soundness without giving up Lisp's expressive power**.

In practice, teams writing Common Lisp + Coalton fall into **two opposite failure modes**:

1. **Boilerplate Explosion (Under-Abstraction / Second-Imposition Walls):**  
   Writing raw, expanded Coalton "just to make the typechecker happy" — burying 3 lines of domain logic inside 30 lines of `(declare ...)` walls, repetitive `(define-instance ...)` blocks, deeply nested monadic plumbing, positional destructuring wildcards, raw FFI casts, and anonymous magic numbers. Human readers stare *at* compiler machinery instead of seeing the domain.
2. **Grammar Explosion (Over-Macroization / Context-Specific Verb Proliferation):**  
   Trying to cure Boilerplate Explosion using *only* *The Trivium*'s call for contraction and *Let Over Lambda*'s macrocraft — by inventing a new bespoke macro, a new suffixed verb family (`body-param-or`, `form-param-or`, `query-param-or`, `match-param-or`, `require-pos-query-i64`), a new mutable side-effect setter (`set-header!`, `set-status!`), or a new 15-option mega-macro every time a new context appears. Within days, the codebase acquires hundreds of competing, context-dependent verbs and wrapper aliases that no human can memorize or compose.

**Neither extreme is readable.** Both destroy comprehension.

A third pillar completes the architecture and prevents **both** failures simultaneously: **Clojure's immutable, data-driven, functional discipline**.

```mermaid
flowchart TB
    subgraph Triad["The Three-Pillar Synthesis for Common Lisp + Coalton"]
        Trivium["PILLAR I — THE TRIVIUM<br/>(Logic, Grammar, Rhetoric)<br/>Clarity & Meaning:<br/>First Imposition, Univocal Terms,<br/>Closed Logical Division, Flat Sorites,<br/>Proportion of Space >= 80% Domain"]
        Clojure["PILLAR II — CLOJURE DATA + FP<br/>(Immutable, Data-Driven, Functional)<br/>Remedy Against Grammar Explosion:<br/>Context-Independent Immutable Values,<br/>100 Pure Functions on 1 Data Shape,<br/>Data First -> Functions -> Macros Last"]
        LOL["PILLAR III — LET OVER LAMBDA<br/>(Hygienic Macrocraft)<br/>Zero-Overhead Compilation:<br/>Top-Down Design, defmacro! (g!/o!),<br/>defunits, Macros-as-Compilers -> Coalton"]
    end

    Trivium <-->|"Prevents Second-Imposition walls<br/>while keeping terms univocal"| Clojure
    Clojure <-->|"Prevents Grammar Explosion<br/>by compiling uniform data literals"| LOL
    LOL <-->|"Compiles contracted syntax<br/>into 0-warning static Coalton"| Trivium
```

### Aristotle's Four Metaphysical Causes Applied to Any CL + Coalton System (*The Trivium*, pp. 214–215)

*The Trivium* observes that every crafted artifact is explained by four causes — with Aristotle's decisive maxim: **"The final cause is first in intention, last in execution."**

| Metaphysical Cause (*The Trivium*, p. 215) | Meaning | Role in Common Lisp + Coalton |
| :--- | :--- | :--- |
| **Final Cause** (*Why — First in Intention*) | Purpose moving the builder. | **Rhetoric (First Imposition):** Domain modules express business entities, rules, and data flows directly to human engineers with high signal-to-noise ratio. |
| **Formal Cause** (*What — Essence*) | Unifying form making the thing what it is. | **Logic (Coalton Static Types + Immutable Data Model):** Nominal IDs, closed ADTs, immutable values, pure functions, and capability-gated effects make illegal states unrepresentable. |
| **Efficient Cause** (*How / Instruments*) | Tools shaping matter into form. | **Grammar (Clojure-Style Uniform Data Specs + *LOL* Hygienic Macros):** A tiny, fixed set of hygienic macros compiles uniform data literals into zero-overhead, zero-warning Coalton. |
| **Material Cause** (*Out of What*) | Underlying physical execution layer. | **Runtime / FFI Substrate:** Native SBCL compilation, OS/C-ABI boundaries, memory pools, I/O, and storage — strictly isolated at the bottom layer. |

---

## 2. Pillar I — *The Trivium*: Logic, Grammar, and Rhetoric in Code

*The Trivium* organizes language around three interlocking arts (pp. 8–10):
- **Logic** governs *the thing-as-it-is-known* — univocal terms, modal truth, closed logical division, valid inference, and freedom from fallacies.
- **Grammar** governs *the thing-as-it-is-symbolized* — combining categorematic and syncategorematic symbols into clean structure.
- **Rhetoric** governs *the thing-as-it-is-communicated* — unity, coherence, emphasis, proportion of space, active verbs, and cutting deadwood so another human grasps the idea effortlessly.

### 2.1 First, Second, & Zero Imposition (*The Eyeglasses Principle*, pp. 36–40) + Curry's *U-Language* (*LOL*, §1.2)

Sister Miriam Joseph distinguishes three planes (*impositions*) on which symbols operate (pp. 36–40, 195–199) — mirroring Haskell Curry's *U-Language* in *Let Over Lambda* (§1.2, pp. 7–8):

| Plane of Discourse | Definition (*The Trivium*, pp. 36–40, 195) | Analogy | In Common Lisp + Coalton |
| :--- | :--- | :--- | :--- |
| **First Imposition & First Intention** | Symbols refer **directly to domain reality** without calling attention to syntax or compiler machinery. | **Looking *through* eyeglasses** cleanly at the world. | Domain values, pure transformations, declarative data specs (`Order`, `OrderStatus`, `calculate-total`, `(:map (:user-id :uuid) (:qty (:i64 :min 1 :max 10)))`). |
| **Second Imposition (Grammar) & Second Intention (Logic)** | Symbols refer **reflexively to themselves** as syntax, types, classes, or plumbing (*"man is a noun"*, *"man is a species"*). | **Staring *at* the eyeglasses** instead of through them. | Walls of `(declare ...)`, repetitive `(define-instance ...)`, positional wildcards `(Order _ _ _ x _ _)`, nested `flat-map` / `from-optional` ladders, macro expansion machinery. |
| **Zero Imposition** | Symbols refer **only to raw physical marks, bytes, or addresses** (*"man has three letters"*). | Examining the glass chemistry and scratches. | Raw CFFI pointers, struct offsets, anonymous byte capacities (`512`, `2048`, `8192`, `1048576`), `(lisp (-> UFix) ...)` casts, mutable host globals. |

#### The Fallacy of *Shift of Imposition* (*The Trivium*, Ch. 9, pp. 195–199)

Mixing planes inside one train of thought is a formal fallacy (*"A banana is yellow; yellow is an adjective; therefore a banana is an adjective"*). Whenever a business module interleaves First Imposition (*"validate order and compute total"*), Second Imposition (*"10 lines of Coalton typeclass declarations and monadic adapters"*), and Zero Imposition (*"`(lisp ...)` + raw byte capacities + FFI calls"*), the human reader's focus is yanked across incompatible mental planes every few lines.

```mermaid
flowchart LR
    subgraph Bad["ANTI-PATTERN: Shift of Imposition"]
        direction TB
        B1["Lines 1-5 (2nd Imposition):<br/>Manual (declare ...) & (define-instance ...) walls"]
        B2["Lines 6-9 (0th Imposition):<br/>(lisp ...) casts, raw byte caps 4096/8192, direct FFI"]
        B3["Lines 10-14 (2nd Imposition):<br/>Nested flat-map / match-None staircases"]
        B4["Lines 15-16 (1st Imposition — BURIED!):<br/>Actual 2 lines of domain logic"]
        B1 --> B2 --> B3 --> B4
    end

    subgraph Good["TARGET: Strict Separation of Imposition Planes"]
        direction TB
        G1["Application Layer — First Imposition<br/>Immutable domain values, pure functions, uniform data specs"]
        G2["Library & Compiler Layer — Second Imposition<br/>Small fixed set of hygienic macros + Coalton typeclasses"]
        G3["FFI & Runtime Layer — Zero Imposition<br/>Thin C-ABI bindings, sizing, memory ownership"]
        G1 ==>|"Compiled via small fixed macro core"| G2 ==>|"Dispatched cleanly"| G3
    end
```

### 2.2 Categorematic vs. Syncategorematic Symbols (pp. 47–48)

- **Categorematic words** name actual realities: **substantives** (`Order`, `Customer`, `Money`, `Invoice`) and **attributives** (`subtotal`, `apply-discount`, `overdue?`).
- **Syncategorematic words** (*form words*) signify nothing alone; they are grammatical cement relating categorematic words.

> **Signal-to-Noise Rule:** In every domain module, categorematic domain terms must visibly dominate syncategorematic plumbing. Aim for **≥ 80% categorematic domain signal** in application files and **≤ 20% structural syntax**.

### 2.3 Contraction vs. Expansion, Enthymemes, & Flat Sorites (pp. 66–67, 138–145)

1. **Contraction vs. Expansion (pp. 66–67):** *"Contraction should characterize language addressed to adults; expansion, that addressed to children."* Coalton's core syntax is the **Expanded** form required by Hindley-Milner inference (`declare`, `define-instance`). Human-facing code should be the **Contracted** form that expands cleanly to 100%-checked Coalton.
2. **Enthymeme — Rigorous Logical Abridgment (pp. 138–140):** An enthymeme omits a known premise while remaining 100% logically valid upon expansion. A clean macro like `def-record` omits repetitive field-by-field serialization boilerplate while Coalton still proves every field type statically.
3. **Sorites — Flat Chains of Inference (pp. 143–145):** A sorites chains steps linearly top-to-bottom so each conclusion becomes the next premise — **never** stair-stepping 6 levels deep inside nested `(match ... ((None) (match ...)))` pyramids.

### 2.4 Univocal Terms, Extension/Intension, Definition, & Logical Division (pp. 34–36, 71–89)

1. **Univocal Terms Eliminate Equivocation (pp. 34–36, 72, 188):**  
   A term must have **one** exact meaning across the entire codebase.
   - **Data level:** Passing raw `I64` for `user_id`, `order_id`, and `price_cents` — or raw `String` for `email`, `uuid`, and `slug` — invites the **Fallacy of Equivocation**. Wrap distinct domain identities in nominal types (`def-id`).
   - **API level (Zero Cross-Package Equivocation):** Never export two *different* functions or macros with the same symbol name from sibling packages (e.g., `pkg-a:render-html` returning a `String` while `pkg-b:render-html` returns a `Response`, or `pkg-a:has-permission` taking 4 args while `pkg-b:has-permission` takes 2).
2. **Inverse Law of Intension & Extension (pp. 77–79):**  
   *"As a term increases in intension, it decreases in extension."* `String` has huge extension (any text) and almost zero intension. A validated `Uuid`, `Email`, or `AuthGrant` has high intension and narrow extension, making invalid states unrepresentable.
3. **Three Rules of Logical Division = Closed Coalton ADTs (pp. 85–88):**
   - **Rule 1:** One basis of division (no mixed categories).
   - **Rule 2:** Mutually exclusive species (no overlapping boolean flag soup like `is-pending` + `is-shipped`).
   - **Rule 3:** Collectively exhaustive species (species equal the whole genus — enforced statically by exhaustive Coalton `match`).
4. **Five Rules of Logical Definition (p. 84):** Every symbol name must be convertible (exact match of name and meaning), positive (not `not-unready`), clear, non-circular, and parallel in structure.
5. **Strictly ONE Canonical Form Per Concept — ZERO Legacy Synonyms (Hard Rule):**  
   Never keep an older imperative constructor, `-auto`/`-raw` suffix variant, keyword alias (`:tx` beside `:tx-mode`), or backward-compatibility wrapper alive alongside a cleaner form. Keeping competing forms violates Logical Division (overlapping species) and Univocal Denotation (synonym sprawl). **Edit in place or delete the superseded symbol in the same change** — exported symbol count must shrink or hold constant, never ratchet upward.

### 2.5 Modality of Propositions & Verbal Mood (pp. 54–55, 90–93)

| Modal Status (*The Trivium*) | Meaning | Coalton Representation | Forbidden Anti-Pattern |
| :--- | :--- | :--- | :--- |
| **Necessary / Indicative** | Guaranteed by invariant | Pure value `A` (`Order`, `OrderId`) | Magic sentinels (`""`, `-1`, `0` meaning "missing") |
| **Contingent / Potential** | May be absent or invalid | `(Optional A)`, `(Result E A)` | Silent clamps, hidden defaults, swallowed errors |
| **Effectful / Capability-Gated** | Interacts with external world | `(Effect :r :e :a)` gated by explicit capabilities | Ambient mutable globals, hidden side effects, raw FFI escapes |

### 2.6 Classical Fallacies Mapped Directly to Software Bugs (Ch. 6 & Ch. 9)

| Classical Fallacy | Definition | Software Anti-Pattern |
| :--- | :--- | :--- |
| **Equivocation** (p. 188) | One symbol shifts meaning across contexts. | Raw `I64`/`String` IDs; same symbol name exported with different signatures in two packages. |
| **Amphiboly** (p. 189) | Ambiguous grammatical structure. | Mixing `&optional` and `&key` in macros; dual positional-and-keyword overloaded forms; 7-wildcard positional destructuring. |
| **Shift of Imposition** (pp. 195–199) | Mixing domain, type-plumbing, and raw-byte planes. | Putting `(lisp ...)`, raw byte literals, `define-instance` walls, or FFI calls inside business code. |
| ***Secundum Quid*** (pp. 199–200) | Treating a context-qualified limitation as universal truth. | Designing around assumptions inherited from another tool/runtime rather than the actual engine's capabilities. |
| **Begging the Question** (p. 205) | Assuming in the premise what must be proved. | Tautological authorization checks or tests that bypass the real invariant. |
| **Bare vs. Material Conjunction** (pp. 110–111) | Lumping unrelated concerns together. | Dumping config, FFI, domain logic, and presentation into one monolithic module. |

### 2.7 Rhetoric: Cutting Deadwood, Consistent Denotation, & Proportion of Space (pp. 28–31, 262–265)

- **Avoid Pedantic Style (p. 30):** Replace verbose chains of mechanical adapters with one direct, clear expression.
- **Consistent Denotation (p. 29):** *"Synonyms, which usually vary in shades of meaning, ought to be avoided, and the same word should be employed throughout to convey the same meaning."*
- **Proportion of Space (pp. 263–265):** Whatever occupies the most vertical lines on screen is what the file is rhetorically emphasizing. If plumbing occupies 70% of a business file, the file is shouting about plumbing and whispering about the business.

---

## 3. Pillar II — *Clojure's Immutable Data-Driven & Functional Discipline*: The Remedy Against Grammar Explosion

### 3.1 Why *The Trivium* + *Let Over Lambda* Alone Lead to Grammar Explosion

If you apply *The Trivium* ("contract boilerplate into First Imposition") and *Let Over Lambda* ("use macros to adapt the language") **without** Clojure's data-driven functional discipline, a predictable catastrophe unfolds:

1. You need to read a JSON body parameter with a default → you invent `body-param`, `body-param-or`, `body-i64`, `body-bool`, `require-body-param`, `require-body-pos-i64`.
2. Next you need an HTML form parameter → you invent `form-param`, `form-param-or`.
3. Next you need a query parameter → you invent `query-param`, `query-param-or`, `query-i64`, `require-query-param`, `require-pos-query-i64`.
4. Next you need a path segment → you invent `match-param`, `match-param-or`, `match-i64`, `require-match-param`, `require-pos-match-i64`.
5. Next you need a template/renderer global → you invent `renderer-global`, `request-renderer-global`, `before-render-set!`, `def-before-render`.
6. Next you need to mutate a response status or header inside a rendered view → you invent `set-status!`, `set-header!`, `set-headers!` (mutating a hidden bag on `req`) *beside* `with-header`, `with-headers`, `response-with-status` (transforming `resp`).
7. Next you try to "clean it up" by bolting 12 special keyword clauses onto `def-handler`, 6 onto `def-renderer`, and 15 onto `def-app` — while keeping old `make-*`, `-auto`, `-raw`, and `*-with-*` builder chains alive!

**Result:** **400+ symbols and dozens of context-specific mini-grammars** for doing the exact same two trivial operations: *looking up/validating values in a map* and *returning an immutable value*!

> **The Root Diagnosis:**  
> **Grammar explodes whenever operations are coupled to contexts and mutable places instead of operating on shared, immutable data shapes.**

### 3.2 Values Over Places — Immutable Data Does Not Change With Context

In Clojure (Rich Hickey, *The Value of Values* & *Simple Made Easy*):
- **Data is an immutable value, independent of where it came from or where it is going.**
- A key-value map of parameters has the **exact same shape** whether it arrived from a JSON request body, a URL-encoded form, a query string, URL path captures, environment configuration, or template globals.
- An HTTP response is a **plain immutable value** (status + headers + body/payload). It is NEVER half-mutated through hidden side-effect setters on a request object (`set-status! req 201`) in one place and constructed functionally (`with-header resp ...`) in another. Because it is an immutable value, **the exact same pure functions operate on it identically in a handler, an exception handler, a middleware/tween, a custom renderer, and a unit test**.
- State is **never** hidden in ambient mutable globals (`defparameter` + `incf`). State transitions are pure functions `(State * Event -> State)` executed explicitly through managed concurrency primitives (`Ref` / `SynchronizedRef`) inside typed effects.

### 3.3 Alan Perlis's Law — "100 Pure Functions on 1 Data Structure"

> *"It is better to have 100 functions operate on one data structure than 10 functions on 10 data structures."* — Alan Perlis

Applied directly to Common Lisp + Coalton:

| Context-Specific Verb Explosion (AVOID) | Clojure Immutable Data + Functional Model (TARGET) |
| :--- | :--- |
| 40+ context verbs (`body-param-or`, `form-param-or`, `query-param-or`, `match-param-or`, `require-pos-query-i64`, `renderer-global`, `valid-uuid-shape?`) | **ONE** immutable `Params` / `JsonValue` data model + **ONE** Malli-style `Schema` data spec (`(:map (:id :uuid) (:qty (:i64 :min 1 :max 10)))`) + **ONE** pure `decode` function working identically across body, form, query, path, config, and globals! |
| Mutable per-request response setters (`set-status!`, `set-header!`, `set-headers!`) competing with pure response builders (`text-ok`, `render-html-status`, `render-json-status`, `with-header`) | **ONE** immutable `Response` value + pure functional transforms (`with-status`, `with-headers`) used identically in handlers, error views, tweens, renderers, and tests. |
| Procedural builder verb chains (`router-with-db`, `router-with-policy`, `policy-with-role`, `policy-with-permission`, `schedule-recurs`, `schedule-spaced`) | **ONE** flat immutable data spec (`(:policy ...)`, `(:schedule ...)`, `(:scope ...)`) parsed once — zero `*-with-*` builder chains. |
| Copy-pasted 8 nav links, 12 stat cards, 9 form cards, or 13-branch `str-starts-with?` path matchers | **ONE** plain immutable list of data records (`*nav-items*`, `*stat-cards*`, `*api-paths*`) processed by standard pure functions (`map`, `filter`, `any?`, `each`) — **zero new macros!** |
| Dual `-auto` / `-raw` / sized FFI wrappers leaking raw `0` buffer caps | Sizing is purely an internal implementation detail of the FFI boundary; public functions expose **ONE** clean unsized signature. |

### 3.4 The Escalation Ladder — Data First, Pure Functions Second, Macros STRICTLY Last

Before writing ANY new function, macro, or DSL clause, walk this **strict 3-step escalation ladder** in order. **Never skip a rung.**

```mermaid
flowchart TD
    Need["New Recurring Need or Pattern"] --> Q1{"STEP 1 — PLAIN IMMUTABLE DATA<br/>Can this be expressed as a plain immutable list,<br/>record, enum, or schema value consumed by<br/>EXISTING pure functions (map/filter/each/decode)?"}
    Q1 -->|"YES (Default — ~70% of cases)"| A1["Write plain immutable data.<br/>ZERO new verbs. ZERO new macros."]
    Q1 -->|"NO"| Q2{"STEP 2 — PURE FUNCTION ON EXISTING DATA SHAPE<br/>Can ONE pure, total, context-independent function<br/>over an existing immutable type solve it everywhere?"}
    Q2 -->|"YES (~25% of cases)"| A2["Add ONE pure function.<br/>NO context suffixes (-or/-auto/-raw),<br/>NO mutable ! setters, NO builder chains."]
    Q2 -->|"NO"| Q3{"STEP 3 — MACRO (LAST RESORT — ~5% of cases)<br/>Does it genuinely require compile-time work?<br/>(1) Coalton declare/instance contraction,<br/>(2) Compiling a uniform reusable data notation,<br/>(3) Lexical binding/control flow?"}
    Q3 -->|"YES"| A3["Extend or write ONE minimal hygienic defmacro!<br/>compiling flat data -> 0-warning Coalton.<br/>Delete any superseded form in the same change."]
    Q3 -->|"NO"| Reject["STOP & REDESIGN THE DATA SHAPE.<br/>If a macro feels needed just to hide ugly calls,<br/>the underlying data abstraction is wrong!"]
```

#### Concrete Discipline of Each Rung

1. **Rung 1 — Plain Immutable Data First:**
   - Have 8 navigation links, 3 locale pills, 12 metric cards, 9 admin forms, or 6 exception paths? Put them in a **plain immutable list of records/tuples** and render or match them with `each` / `map` / `any?`.
   - Have a finite set of states, sizes, roles, or transitions? Put them in a **closed `def-enum`** (one data definition replaces 5 string-matching helper functions!).
2. **Rung 2 — Pure, Context-Independent Functions Second:**
   - Operate on the **general immutable type**, never on a narrow context.
   - Example: Instead of `body-param-or`, `form-param-or`, `query-param-or`, `match-param-or`, `renderer-global`, provide **one** pure `(param-get params key)` and **one** pure `(decode schema params)` that work on ANY `Params` value — regardless of where `params` came from.
   - Never add `-auto`, `-raw`, `-v2`, or `require-pos-*-i64` suffix variants. Fix the one canonical function in place.
3. **Rung 3 — Macros Strictly Last (And Never Mega-Macros):**
   - A macro is justified **ONLY** when pure data + pure functions genuinely cannot do the job:
     1. **Coalton Boilerplate Contraction:** Emitting invisible `(coalton:declare ...)` and standard typeclass instances (`def-id`, `def-enum`, `def-record`, `def-fn`, `def-const`).
     2. **Compiling Uniform Reusable Data Notations:** Compiling a **small, fixed, general-purpose** data syntax (Malli schema literals, Hiccup HTML trees, HoneySQL query maps, declarative route tables, `defunits` compile-time units) into zero-overhead monomorphized Coalton + compile-time verification.
     3. **Lexical Control Flow:** Binding forms that control evaluation order or flatten nested pattern matches (`do`, `cond-some`).
   - **STRICTLY FORBIDDEN Uses of Macros:**
     - Wrapping an existing function just to rename or reorder arguments.
     - Creating a new macro for a one-off domain table (use Rung 1 data instead!).
     - Bolting 10+ context-specific keyword clauses onto a mega-macro (e.g., stuffing body validation, step-up auth, header mutation, and response building into one special syntax on `def-handler` when plain `(decode schema (req-params req))` + immutable `Response` works uniformly in *every* function, handler, and test!).
     - Accepting keyword synonym aliases (`(:tx :tx-mode)`, `(:id :record-id)`) or dual positional-and-keyword syntaxes.

### 3.5 Replace-in-Place, Never Stack Wrappers (The Anti-Drift Invariant)

Grammar Explosion happens incrementally: every "improvement" adds a new symbol while keeping the old one "for backward compatibility." Over ten iterations, symbol count triples and every file uses a different dialect.

**Hard Invariant:**
- Whenever a cleaner data shape, function, or macro supersedes an older one, **edit the authoritative definition in place OR delete the old symbol and update every call site in the same commit**.
- **Exported symbol count and macro count must shrink or hold constant — never ratchet upward by stacking wrappers.**
- **Strict Layer Firewall:** Application-facing DSL packages export **only** the single canonical First-Imposition vocabulary — never dual `make-*` constructors, `*-with-*` builder chains, `*-raw`/`*-auto` variants, low-level FFI primitives, or unused orphan macros.

### 3.6 Why Clojure's Data-Driven Style Shines Even Brighter on SBCL + Coalton

In Clojure, data-driven specs (Malli schemas, Hiccup HTML, HoneySQL queries, Reitit routes) are typically interpreted at runtime via dynamic maps and keywords.

In **SBCL + Coalton**, you keep **Clojure's exact flat, readable, keyword-keyed data shapes** for human authors — and Common Lisp macros compile those data literals **at compile time** into:
- Monomorphized, zero-allocation Coalton 0.2 ADTs and functions (zero runtime map-parsing overhead in hot paths),
- Exhaustive Hindley-Milner static type checking (compile-time rejection of missing fields, wrong types, unhandled states), and
- Static external verification (compile-time schema, query, template, or route proofs).

You get **Clojure's simplicity and small, uniform vocabulary** *plus* **Coalton's static guarantees and native speed**.

---

## 4. Pillar III — *Let Over Lambda*: Hygienic Zero-Overhead Macro Compilation

When Rung 3 genuinely justifies a macro, Doug Hoyte's *Let Over Lambda* supplies the craft required to keep macros tiny, safe, composable, and transparent.

### 4.1 Top-Down Design (*LOL* §5.2, p. 111)

> *"When designing a lisp macro, you want to start with the abstraction first. You want to write programs that use the macro long before you write the macro itself."*

1. Draft the ideal **First-Imposition** caller using plain immutable data and pure functions first.
2. Verify it passes the **Escalation Ladder** (confirming data + pure functions alone cannot eliminate the remaining boilerplate or compile-time check).
3. Write the minimal hygienic macro that compiles that exact surface into 0-warning Coalton. Inspect with `macroexpand-1`.

### 4.2 Hygiene by Craft: `defmacro/g!`, `defmacro!`, `g!`, & `o!` (*LOL* §3.5–3.6, §6.6)

Manual `(let ((g1 (gensym)) ...) ...)` makes macro definitions unreadable and invites two classic bugs: **accidental variable capture** and **double evaluation of arguments**.

- **`g!name` (Automatic Named Gensyms):** Every `g!`-prefixed symbol in a `defmacro!` body binds to `(gensym "NAME")`, producing readable `macroexpand-1` names (`#:REQ184`) instead of opaque `#:G998`.
- **`o!arg` (Automatic Once-Only):** Every `o!`-prefixed parameter evaluates its argument form **exactly once, left-to-right**, binding the result to its matching `g!arg` gensym.
- **Sub-Lexical Scope (§6.6, pp. 178–179):** `defmacro!` discovers `g!` symbols syntactically before inner macroexpansion; always mention `g!` symbols directly in the `defmacro!` body or pass gensyms explicitly to helper functions.
- **Never Mix `&optional` and `&key` (p. 64 fn. 20):** Forbidden in every macro lambda list (eliminates amphiboly).

```lisp
(defmacro defmacro/g! (name args &body body)
  (let ((syms (remove-duplicates (remove-if-not #'g!-symbol-p (flatten body)))))
    (multiple-value-bind (forms decls doc) (parse-body body :documentation t)
      `(defmacro ,name ,args
         ,@(when doc (list doc))
         ,@decls
         (let ,(mapcar (lambda (s) `(,s (gensym ,(subseq (symbol-name s) 2)))) syms)
           ,@forms)))))

(defmacro defmacro! (name args &body body)
  "Define a hygienic macro with automatic `g!` gensyms and `o!` once-only evaluation."
  (let* ((os (remove-if-not #'o!-symbol-p (flatten args)))
         (gs (mapcar #'o!-symbol-to-g!-symbol os)))
    (multiple-value-bind (forms decls doc) (parse-body body :documentation t)
      `(defmacro/g! ,name ,args
         ,@(when doc (list doc))
         ,@decls
         `(let ,(mapcar #'list (list ,@gs) (list ,@os))
            ,(progn ,@forms))))))
```

### 4.3 Compile-Time Domain Units (`defunits`, *LOL* §3.2 & §5.2)

Anonymous integers (`3600`, `1048576`, `31536000`, `3000`) are Zero-Imposition noise. Compile-time unit chaining (`defunits`) folds domain quantities to exact integer constants at macroexpansion time with **zero runtime dispatch**:

```lisp
(defunits bytes b
  (kb (1024 b))
  (mb (1024 kb)))

(defunits seconds s
  (m (60 s))
  (h (60 m))
  (d (24 h)))

(defunits ms ms
  (s (1000 ms))
  (m (60 s)))

;; Call sites read in First Imposition and compile to exact integer constants:
:max-body   (bytes 1 mb)      ; -> 1048576
:cache-ttl  (seconds 1 h)     ; -> 3600
:retry-wait (ms 3 s)          ; -> 3000
```

### 4.4 Selective Adoption of *Let Over Lambda* Under Coalton + Clojure Immutability

Not every classical dynamic-Lisp trick fits statically typed, immutable Coalton:

| *Let Over Lambda* Technique | Verdict | Rationale |
| :--- | :---: | :--- |
| **Top-Down Design (§5.2)** | **ADOPT** | Always design the immutable data shape & readable call site first. |
| **`defmacro!` (`g!` / `o!`, §3.5–3.6)** | **ADOPT** | Guarantees hygiene and once-only evaluation with zero manual `gensym` noise. |
| **`defunits` Compile-Time Units (§3.2, §5.2)** | **ADOPT** | Eliminates magic byte/duration literals with zero runtime cost. |
| **Macros-as-Compilers (§7.6–7.7)** | **ADOPT** | Compiles Clojure-style data specs (Malli, Hiccup, routes, SQL) into 0-warning Coalton. |
| **Reader Security (§4.6)** | **ADOPT** | Never invoke the CL reader on untrusted external input; use typed parsers. |
| **Custom Read Macros (`#"`, `#~`, §4.1–4.4)** | **REJECT** | Breaks Coalton readtables, tooling, and readability; stick to clean S-expressions. |
| **Mutable `pandoriclet` / Runtime Hotpatching (§6.5, §6.7)** | **REJECT** | Violates Clojure/Coalton immutability and thread safety; use pure values + managed `Ref`. |
| **Dynamic `dlambda` Dispatch (§5.7)** | **REPLACE WITH ADTs** | Closed Coalton ADTs give native speed plus compile-time exhaustiveness (*Trivium* Logical Division). |
| **Unbounded Anaphoric Macros (§6.1–6.4)** | **RESTRICT** | Avoid hidden implicit variables (`it`); keep values and authority proofs explicit. |

### 4.5 The Three-Pillar Synthesis Matrix

| Concern | *The Trivium* | *Clojure Data + FP* | *Let Over Lambda* + Coalton 0.2 |
| :--- | :--- | :--- | :--- |
| **Domain Identity** | Univocal Terms (§2.4) | Distinct typed values | `(def-id OrderId :i64)` (1 line, 0 equivocation) |
| **Finite States** | Closed Logical Division (§2.4) | Data-driven state tables | `(def-enum OrderStatus ...)` (exhaustive `match`) |
| **Input Validation** | High Intension, Modality (§2.4–2.5) | **ONE** Malli schema for all contexts | `def-schema` compiles `(:map ...)` → typed Coalton `Schema` |
| **Output / Responses** | Consistent Denotation (§2.7) | **ONE** immutable `Response` value | Pure `(resp ...)` + pure transforms everywhere |
| **UI Lists & Tables** | Proportion of Space (§2.7) | Plain immutable data + `map`/`each` | Declarative Hiccup tree compiled into zero-alloc sink ops |
| **Nested `Optional`s** | Flat Sorites (§2.3) | `some->` / `cond-let` | Hygienic `cond-some` macro (1 flat table, 0 staircases) |
| **Quantities** | No Zero-Imposition Noise (§2.1) | Explicit domain data | `defunits` compile-time constant folding |
| **API Evolution** | Zero Legacy Synonyms (§2.4 #5) | Small stable functional core | Replace-in-place; never stack `-auto`/`-raw`/`make-*` wrappers |

---

## 5. Universal Before → After Patterns (100% Project-Agnostic)

### 5.1 Nominal IDs & Closed ADTs (Replacing Raw Primitives & Stringly-Typed Switches)

```lisp
;; AVOID: Equivocal raw I64s & stringly-typed switches with silent fallthroughs
(define (size-surcharge size)
  (cond ((== size "small")  0)
        ((== size "medium") 75)
        ((== size "large")  150)
        (True               0)))  ; silent fallback hides invalid input!

;; PREFER: Univocal nominal ID + closed exhaustive enum carrying its domain data
(def-id OrderId :i64)

(def-enum DrinkSize (:code-type :i64 :code-fn size-surcharge-cents)
  (SizeSmall  :small  :code 0)
  (SizeMedium :medium :code 75)
  (SizeLarge  :large  :code 150))
```

### 5.2 One Immutable `Params` + One Malli Schema (Replacing 40 Context-Specific Param Verbs)

```lisp
;; AVOID: Context-specific verb explosion + imperative extraction/validation wall repeated in every handler
(pld <- (req-body-params req))
(let role-id  = (str-trim (body-param-or pld :role-id "")))
(let new-name = (str-trim (body-param-or pld :new-name "")))
(let stamp    = (str-trim (body-param-or pld :concurrency-stamp "")))
(require (valid-uuid-shape? role-id) (HttpBadRequest "invalid_role_id"))
(require (non-empty? new-name)       (HttpBadRequest "missing_new_name"))

;; PREFER: ONE reusable Malli data schema + ONE pure `decode` function working on ANY Params
;;         (JSON body, HTML form, query string, path params, renderer globals, or config!)
(def-schema RenameRoleInput
  (:map
    (:role-id           :uuid   :error "invalid_role_id")
    (:new-name          :string :trim True :non-empty True :error "missing_new_name")
    (:concurrency-stamp :string :trim True :default "")
    (:password          :string :default "")))

;; Identical pure call regardless of whether `params` came from JSON, form, query, or unit test:
(input <- (decode RenameRoleInput (req-params req)))
(new-stamp <- (rename-role (.role-id input) (.concurrency-stamp input) (.new-name input)))
```

Notice what disappeared:
- Zero `body-param-or` / `form-param-or` / `query-param-or` / `match-param-or` / `require-body-pos-i64` verb explosion.
- Zero hand-rolled `valid-uuid-shape?` with `str:substring` and magic indices (`36, 8, 9, 13, 14, 18, 19, 23, 24`).
- Zero bloated 15-clause mega-macros on `def-handler`: `RenameRoleInput` is a **first-class immutable data schema** reusable across HTTP handlers, CLI tools, background jobs, and unit tests!

### 5.3 One Immutable `Response` Value (Replacing Mutable Request Bags & Variant Soup)

```lisp
;; AVOID: Mutable side-effect bag on `req` mixed with pure transforms & 10 response helpers
(set-status! req 201)
(set-header! req :cache-control "no-store")
(eff-succeed payload)          ; relies on hidden mutable state on `req`!

;; AVOID: Proliferation of context-specific response & request accessor verbs
(let ((name (opt-or "world" (match-param req "name"))))
  (resp <- (html-ok req (hello-page name)))
  (pure (with-header resp :x-greet-link "/hello/world")))

;; PREFER: ONE immutable Ring Spec 1.5.1 keywordized map value + universal map ops
;;         (`get`, `get-in`, `assoc`, `assoc-in`, `dissoc`), bare response maps (zero forced
;;         `(response ...)` wrapper verb!), Ring destructuring, and transparent `Effect`/`Result`
;;         auto-lifting (`LiftRing`/`IntoRingReturn`, `LiftMer`/`IntoMerReturn`)!
(def-handler hello ((:body (inp OrderInput-schema) :as req))
  (dest <- (url-path req :orders))       ; auto-lifted across error types!
  (let name = (get-in req (:path-params :name) "world"))
  (:status 201
   :headers (:cache-control "no-store" :x-location dest)
   :json (OrderReply name (.item inp))))

;; Pure functional transformation on an immutable RingResponse works identically in
;; handlers, middleware/tweens, exception views, renderers, and zero-port unit tests:
(-> resp
    (assoc :status 201)
    (assoc-in (:headers :cache-control) "no-store"))
```

### 5.3.1 Ring Spec 1.5.1 Base-Server Layering (`cl/effect_ring/` -> `cl/mer/`)

Following Clojure's **Ring Spec 1.5.1** and **Fast-Twitch** design, HTTP transport is strictly separated into a minimal, standalone, immutable-map base layer (`cl/effect_ring/`, nickname `ring:`) on top of the Rust Effect runtime, while higher-level application frameworks (`cl/mer/`) layer strictly on top of that single request/response model with **zero** competing HTTP envelopes:

- **One immutable `RingRequest` / `RingResponse :r`:** Both standalone `ring:` apps and `mer:` apps return `(RingResponse :r)` carrying a closed `RingBody :r` ADT (`BodyEmpty`, `BodyText`, `BodyBytes`, `BodyHtml`, `BodyJson`, `BodyFile`, `BodyStream`, `BodySuspense`, `BodySse`, `BodyWebSocket`, `BodyAlreadyStreamed`).
- **One universal keywordized map vocabulary (`get`, `get-in`, `assoc`, `assoc-in`, `dissoc`):** Compiles statically in Coalton across `RingRequest`, `MerRequest :ctx`, `RingResponse :r`, `eff:Params`, headers, `eff:JsonValue`, and nominal `def-ring-key` extensions — eliminating dozens of single-purpose `req-*`/`with-*` verbs.
- **Bare keywordized response maps (no forced `(response ...)` verb):** Inside `def-handler`, `def-exception-handler`, `def-middleware`, and `def-tween`, tail forms starting with a Ring response keyword (`(:status 200 :body "Hi")`, `(:status 201 :json val)`, `(:html (page ...))`, `(:redirect dest)`, `(:suspense doc)`, `(:sse fn)`, `(:ws-listener ...)`) compile directly into typed, lifted `RingResponse :r` values.
- **Transparent `Effect`/`Result` auto-lifting & package `:context` inference:** Every `<-` step inside handlers/middleware lifts subsystem errors (`SqlError`, `IdentityError`, `WebError`, `HtmlError`, `ServerError`, `SchemaError`, `CmsError`, `RuntimeError`) automatically, and `(def-app-package #:app :context RootResource)` infers `(MerRequest RootResource)` so handlers simply write `(def-handler home (req) ...)`.

### 5.4 Plain Immutable Data Lists + Pure Functions (Replacing Copy-Pasted UI & Prefix Matchers)

```lisp
;; AVOID: 8 copy-pasted HTML links (or inventing a custom `def-navbar` macro!)
(:a :class (nav-class active "home")    :href (url-path req :home)    (t! req :nav_home))
(:a :class (nav-class active "menu")    :href (url-path req :menu)    (t! req :nav_menu))
(:a :class (nav-class active "orders")  :href (url-path req :orders)  (t! req :nav_orders))
;; ... repeated 8 times ...

;; PREFER (Rung 1 — Plain Immutable Data + Existing `each`!):
(def-const nav-items
  (list (NavItem "home"   :home   :nav_home)
        (NavItem "menu"   :menu   :nav_menu)
        (NavItem "orders" :orders :nav_orders)))

(each (item nav-items)
  (:a :class (if (== active (.id item)) "nav-link active" "nav-link")
      :href  (url-path req (.route item))
      (t! req (.label-key item))))
```

```lisp
;; AVOID: 13-branch hand-coded path matcher repeated across 6 exception clauses
(def-fn api-request? ((req Request) -> :bool)
  (let ((p (req-path req)))
    (or (str-starts-with? p "/api/")
        (str-starts-with? p "/orders/")
        (== p "/health") ...)))

;; PREFER: Pure data specification in the route/exception table itself:
(:exceptions
  ((:not-found :unauthorized :bad-request :conflict :general)
   json-error-view
   :paths ("/api/*" "/orders*" "/health*")))
```

### 5.5 Flat `cond-some` & Native ADT `match` in Views (Eliminating Staircases & Workarounds)

```lisp
;; AVOID: 5-level nested match/None staircase ending in 15 closing parens
(match (strip-prefix "### " ln)
  ((Some body) (MdH3 body))
  ((None)
    (match (strip-prefix "## " ln)
      ((Some body) (MdH2 body))
      ((None)
        (match (strip-prefix "# " ln)
          ((Some body) (MdH1 body))
          ((None) (MdPara ln)))))))

;; PREFER: Flat Trivium Sorites via ONE small `cond-some` combinator
(cond-some
  ((body (strip-prefix "### " ln)) (MdH3 body))
  ((body (strip-prefix "## "  ln)) (MdH2 body))
  ((body (strip-prefix "# "   ln)) (MdH1 body))
  (:else                           (MdPara ln)))
```

```lisp
;; AVOID: Double-matching an ADT inside a view macro that lacks `match`
(when-html (match blk ((MdH1 _) True) (_ False))
  (:h1 (match blk ((MdH1 xs) xs) (_ Nil))))
(when-html (match blk ((MdFence _) True) (_ False))
  (:pre (:code (match blk ((MdFence s) s) (_ "")))))

;; PREFER: Native exhaustive `match` inside the view DSL (zero non-exhaustive `_` fallbacks!)
(match blk
  ((MdH1 xs)    (:h1 (emit-inlines xs)))
  ((MdFence s)  (:pre (:code s)))
  ((MdPara xs)  (:p  (emit-inlines xs))))
```

### 5.6 Zero Magic Numbers & Clean FFI Boundaries

- **Domain quantities** use compile-time `defunits`: `(bytes 1 mb)`, `(seconds 1 h)`, `(ms 3 s)` — never raw `1048576`, `3600`, or `3000`.
- **Buffer sizing** lives exclusively inside the Layer 0/1 FFI boundary (two-phase query/grow or verified regional budget derivation) — never exposed as trailing `0` or arbitrary `512`/`8192` integers in public APIs, and never split into `foo` vs `foo-auto` vs `foo-raw` duplicates.

### 5.7 Library Internals Held to the Same Standard

Core libraries are read and maintained by humans too. Never dump 30 copy-pasted FFI wrappers, 25 manual `.field` accessor `declare`/`define` pairs, or 10 duplicate `*-with-*` builder functions inside library modules when one small `def-record` or `def-ffi-effect` macro or one immutable data spec keeps the library itself crisp and univocal.

### 5.8 Anchoring the Logic Pillar with Mechanized Proofs (ACL2 Alongside Coalton)

Coalton's Hindley–Milner type system proves algebraic exhaustiveness, nominal separation, and capability requirements statically, while **ACL2** (*A Computational Logic for Applicative Common Lisp*) proves multi-step inductive laws that static types alone cannot express — state-machine transition invariants, termination and soundness of graph/ordering algorithms, security policy non-bypassability, and exact integer partition arithmetic.

To keep **Logic** rock-solid without introducing dialect sprawl or dev-loop friction:

1. **Zero-Drift Dual Execution for Pure Decision Kernels:** Keep critical first-order decision algorithms (ACL evaluation, deterministic topological sort, capacity arithmetic, protocol reducers) as pure ANSI Common Lisp functions certified in ACL2 `:logic` mode with `:verify-guards t`, **0 `skip-proofs`**, and **0 unauthorized trust tags**, then compile those exact same files natively in SBCL through a minimal `#-acl2` compatibility shim — **0 bytes of ACL2 ever enter runtime binaries**.
2. **Strict Layer Isolation (Zero ACL2 Leakage):** Confine ACL2 proof books (`defthm`, `include-book`, `in-theory`, `encapsulate`, `mbe`) strictly to a dedicated `formal/` verification tree. Never leak proof syntax or proof-only packages into consumer applications, UI layers, or everyday Coalton modules, and never duplicate higher-order monads or macro DSLs in ACL2.
3. **Decoupled Gate + Runtime Trace Conformance:** Run ACL2 certification as a cached verification gate decoupled from interactive REPL/SLY reloads, and pair cross-boundary protocol models with automated runtime trace conformance tests asserting live execution traces satisfy the ACL2-proven transition relation.

---

## 6. Technical Rules for Combining Common Lisp Macros with Coalton 0.2 & SBCL

1. **Zero-Warning Invisible `(coalton:declare ...)`:** Coalton warns on exported `(define ...)` without `(declare ...)`. Every definition macro (`def-const`, `def-fn`, `def-id`, `def-enum`, `def-record`, `def-schema`) must emit exact `(coalton:declare ...)` forms so builds achieve **0 errors and 0 warnings** without declaration walls.
2. **Hygiene & Lisp-2 Discipline:**
   - Use `defmacro!` (`g!` / `o!`) for all non-trivial macros.
   - Package-qualify every emitted symbol (`coalton:do`, `coalton:match`, `coalton-prelude:Some`, etc.) so macros expand cleanly in any caller package.
   - Never collide with Coalton prelude/class symbols (`ok`, `err`, `fail`, `empty`, `tail`, `Traversable`).
   - Always parenthesize zero-argument constructors in Coalton `match` arms: `(True)`, `(False)`, `(None)`, `(Nil)`.
   - Never mix `&optional` and `&key` in macro lambda lists.
   - Never call `cl:eval` inside macroexpanders.
   - Never wrap runtime `defun`s in top-level `(eval-when (:compile-toplevel :load-toplevel :execute) ...)` unless actually called by a macro in the same file (prevents `REDEFINITION-WITH-DEFUN` warnings).
3. **Zero Custom Read Macros:** Do not introduce `#"` / `#~` / `#f` dispatch read macros; stick to clean S-expressions compatible with Coalton and SLY.
4. **Never Walk Arbitrary User Code Naively (*LOL* §5.4):** Transform only the macro's own structured data clauses; leave Coalton expressions to Coalton's lexical scoping.
5. **Never Hide Essential Authority or Fail Silently:** Contract boilerplate, never security checks, authorization decisions, transaction boundaries, or domain errors. Never silently clamp, default, or swallow errors inside macros.

---

## 7. The Universal 14-Point Code Review & Automated Enforcement Gate

Before considering any Common Lisp + Coalton module or application complete, verify **all 14 gates** (and back them with an automated static + package-introspection check in CI so regressions fail the build immediately):

- [ ] **1. Escalation Ladder Honored (Data → Pure Functions → Macros Last):** Was every table, list, configuration, or transformation expressed first as plain immutable data + existing pure functions, using macros *only* at genuine compile-time/grammar boundaries?
- [ ] **2. Immutable, Context-Independent Data Shapes:** Do core values (`Params`, `Response`, `Schema`, domain records/ADTs) keep the same immutable shape across all contexts — with zero mutable per-request side-effect bags (`set-*!`) and zero ambient mutable globals (`defparameter` + `incf`)?
- [ ] **3. Zero Grammar / Verb-Family Explosion:** Are there zero context-specific accessor families (`body-param-or`/`form-param-or`/`query-param-or`/`match-param-or`), zero `*-with-*` builder chains, zero `-auto`/`-raw` suffix duplicates, and zero bloated multi-concern mega-macros?
- [ ] **4. Strictly ONE Canonical Form Per Concept (Replace-in-Place):** Are there zero legacy aliases, zero dual `make-*` constructors exported beside keyword macros, zero in-macro keyword synonym arms (`(:a :b)`), and zero dual positional-vs-keyword amphiboly?
- [ ] **5. Zero Cross-Package Equivocations & Clean Layer Firewall:** Does every concept have ONE owning package and ONE canonical symbol name? Do application DSL packages export ONLY First-Imposition vocabulary with zero low-level leaks and zero unused orphan macros?
- [ ] **6. First-Imposition & Proportion-of-Space Test:** Can a domain engineer read every application file top-to-bottom at **≥ 80% categorematic domain signal** without staring at `(coalton-toplevel ...)`, `(declare ...)`, or `(define-instance ...)` walls?
- [ ] **7. Univocal Nominal Terms & Exhaustive Logical Division:** Are distinct identifiers nominal (`def-id`) and finite states closed ADTs (`def-enum`) with exhaustive `match` and zero nullable sentinels (`0`/`""` meaning absent)?
- [ ] **8. Flat Sorites (Zero Nesting Staircases):** Are nested `Optional`/`Result` chains flattened (`do`, `cond-some`) and view branches expressed with native `match`/`if` (zero `when-html (match ...)` workarounds)?
- [ ] **9. Zero Magic Numbers & Compile-Time Units (`defunits`):** Are all byte sizes, durations, and limits expressed through compile-time units or derived from configuration — zero anonymous integers (`256`, `512`, `1024`, `4096`, `8192`, `1048576`, `3000`) or trailing `0` buffer capacities?
- [ ] **10. Zero Hardcoded Structured Markup, JSON, or Internal URLs:** Are markup, JSON, SQL, and internal URLs produced exclusively through typed data/DSL representations?
- [ ] **11. Hygienic Macrocraft (`defmacro!`) & Safe Anaphora:** Are all macros free of variable capture (`g!`), double evaluation (`o!`), `&optional`+`&key` mixing, `cl:eval` in expanders, and custom read macros?
- [ ] **12. Zero Imposition Strictly Confined:** Are raw `(lisp ...)`, `cffi`, FFI calls, and low-level sink tag ops completely absent from application code and confined strictly to the bottom FFI/library boundary?
- [ ] **13. Library Internals Held to the Same Bar:** Are repetitive FFI wrappers, accessor walls, and bitflags inside library code contracted cleanly with zero copy-paste duplication?
- [ ] **14. Zero Compiler Warnings + Automated Anti-Drift Gate:** Does the entire codebase compile with **0 errors and 0 warnings**, pass all positive tests and compile-fail negative proofs, AND pass an automated static + package-introspection gate with **0 violations**?
