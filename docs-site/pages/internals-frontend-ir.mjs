import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-frontend-ir",
  title: "Frontend and Intermediate Representation",
  group: "Internals",
  description:
    "How sunbeam-frontend parses and transforms TypeScript with OXC, resolves modules, unboxes immutable captures, promotes mutable cells, and validates sunbeam-ir.",
  body: `
<p>
  <code>crates/sunbeam-frontend</code> turns a TypeScript or JavaScript entry file and its entire
  transitive dependency graph into a validated <code>IrProject</code> defined in
  <code>crates/sunbeam-ir</code>. This chapter covers parsing, TypeScript and JSX stripping, module
  resolution, lexical scope and closure capture analysis, CommonJS interop, JSON modules, and IR
  structural validation.
</p>

${h2("OXC parsing, semantic analysis, and transformation")}
<p>
  Each source file is processed inside a dedicated arena (<code>oxc_allocator::Allocator</code>) in
  <code>crates/sunbeam-frontend/src/parser.rs</code>:
</p>

${codeBlock(
`Source text
  │  LineIndex::new(source)                  % O(log N) byte-offset -> 1-based (line, col)
  ▼
oxc_parser::Parser (SourceType inferred from extension: .ts .tsx .mts .cts .js .jsx .mjs .cjs)
  │  preserve_parens: true, allow_return_outside_function: false
  ▼
if source_type.is_typescript() || source_type.is_jsx():
  ├── oxc_semantic::SemanticBuilder::new()
  │     .with_excess_capacity(2.0)
  │     .with_enum_eval(true)
  │     .build(&program)
  └── oxc_transformer::Transformer::new(allocator, path, &transform_opts)
        .build_with_scoping(scoping, &mut program)
  ▼
Pure JavaScript AST (Program<'a>) + LineIndex`,
  "text"
)}

<p>
  The frontend configures <code>TransformOptions</code> from the nearest discovered
  <code>tsconfig.json</code>:
</p>
<ul>
  <li>
    <strong>TypeScript options</strong>: <code>allow_namespaces: true</code>,
    <code>allow_declare_fields: true</code>, <code>only_remove_type_imports: false</code> (type-only
    imports are elided automatically), and <code>useDefineForClassFields: false</code> maps to
    <code>remove_class_fields_without_initializer: true</code> plus
    <code>assumptions.set_public_class_fields = true</code>.
  </li>
  <li>
    <strong>JSX runtime</strong>: defaults to <code>JsxRuntime::Classic</code> so standalone
    <code>.tsx</code> files work with <code>React.createElement</code> or a custom
    <code>jsxFactory</code> without requiring <code>react/jsx-runtime</code> in
    <code>node_modules</code>. Setting <code>"jsx": "react-jsx"</code> or
    <code>"react-jsxdev"</code> switches to <code>JsxRuntime::Automatic</code> and honors
    <code>jsxImportSource</code>.
  </li>
  <li>
    <strong>Decorators</strong>: <code>DecoratorOptions { legacy: false, emit_decorator_metadata: false }</code>
    leaves decorator AST nodes intact so <code>ModuleLowerer</code> can lower them directly without
    injecting external <code>@oxc-project/runtime</code> helper imports.
  </li>
</ul>

${h2("tsconfig.json and package.json resolution")}
<p>
  Before walking the module graph, <code>compile_project</code> locates the effective
  <code>tsconfig.json</code> by checking explicit options first and otherwise walking upward from the
  canonical entry file via <code>TsConfig::discover</code>.
</p>
<ul>
  <li>
    <strong>JSONC and <code>extends</code></strong>: <code>strip_jsonc</code> performs a two-pass
    string-aware strip of <code>//</code> line comments, <code>/* ... */</code> block comments, and
    trailing commas before <code>}</code> or <code>]</code>. <code>TsConfig::load</code> recursively
    follows single or array <code>extends</code> (both relative paths and <code>node_modules</code>
    packages) with cycle detection, preserving <code>paths_base_dir</code> for inherited
    <code>baseUrl</code> and <code>paths</code> mappings.
  </li>
  <li>
    <strong>Project root</strong>: chosen in priority order from explicit
    <code>FrontendOptions::project_root</code>, the discovered <code>tsconfig.json</code> directory,
    the nearest <code>package.json</code> directory, or the entry file's parent directory.
  </li>
  <li>
    <strong>Module format detection</strong>: <code>detect_module_format</code> checks explicit
    extensions (<code>.mjs</code>/<code>.mts</code> as ESM; <code>.cjs</code>/<code>.cts</code> as
    CJS), top-level ESM <code>import</code>/<code>export</code> declarations, the nearest
    <code>package.json</code> <code>"type"</code> field (<code>"module"</code> vs
    <code>"commonjs"</code>), and finally defaults <code>.ts</code>/<code>.tsx</code> to ESM and
    <code>.js</code>/<code>.jsx</code> to CJS.
  </li>
</ul>

${h2("ImportSource classification and dual-mode oxc_resolver")}
<p>
  <code>ModuleResolver</code> (<code>crates/sunbeam-frontend/src/resolver.rs</code>) wraps two
  <code>oxc_resolver::Resolver</code> instances sharing an underlying filesystem cache:
  <code>oxc_esm</code> (export conditions <code>["sunbeam", "node", "import", "require", "default"]</code>,
  <code>main_fields: ["module", "main"]</code>) and <code>oxc_cjs</code> (conditions
  <code>["sunbeam", "node", "require", "default"]</code>,
  <code>main_fields: ["main", "module"]</code>). Both configure TypeScript ESM
  <code>extension_alias</code> remapping (<code>.js</code> to <code>.ts</code>/<code>.tsx</code>/<code>.js</code>/<code>.jsx</code>,
  <code>.mjs</code> to <code>.mts</code>/<code>.mjs</code>, <code>.cjs</code> to <code>.cts</code>/<code>.cjs</code>).
</p>
<p>
  Every specifier is classified into one of five <code>sunbeam_ir::ImportSource</code> variants in
  fixed precedence order:
</p>

${table(
  ["Priority", "ImportSource Variant", "Matched Specifiers", "Notes"],
  [
    [
      "1",
      "<code>OtpModule { module_atom }</code>",
      "<code>\"otp:&lt;module&gt;\"</code> (e.g. <code>\"otp:lists\"</code>, <code>\"otp:interop\"</code>)",
      "Resolved at runtime via <code>sunbeam_rt:import_otp/1</code>; not added to the TS build graph.",
    ],
    [
      "2",
      "<code>ErlExtern { module_atom, source_path: None }</code>",
      "<code>\"erl:&lt;module&gt;\"</code>",
      "References an Erlang module already on the BEAM code path.",
    ],
    [
      "3",
      "<code>SunbeamBuiltin(canonical)</code>",
      "<code>\"sunbeam\"</code>, <code>\"sunbeam/*\"</code> (13 modules in <code>SUNBEAM_BUILTINS</code>) and legacy <code>\"sunbeam\"</code> / <code>\"sunbeam/*\"</code> aliases",
      "Normalized by <code>normalize_sunbeam_builtin/1</code> to canonical <code>\"sunbeam*\"</code> names. Unknown subpaths fail at compile time.",
    ],
    [
      "4",
      "<code>NodeBuiltin { specifier }</code>",
      "<code>\"node:*\"</code> or any of the 58 sorted bare names in <code>NODE_BUILTINS</code>",
      "Leading <code>node:</code> prefix is stripped; checked via binary search on <code>NODE_BUILTINS</code>.",
    ],
    [
      "5",
      "<code>ErlExtern { module_atom, source_path: Some(path) }</code>",
      "Relative or <code>tsconfig</code>-aliased paths ending in <code>.erl</code>",
      "Parses <code>-module(Name).</code> (comment-aware) to obtain <code>module_atom</code> and records an <code>ErlExternFile</code> for <code>erlc</code>.",
    ],
    [
      "6",
      "<code>Relative { module_atom, resolved_path }</code>",
      "Relative files, <code>node_modules</code> packages, <code>package.json</code> <code>exports</code>/<code>imports</code>, and <code>tsconfig</code> <code>paths</code>/<code>baseUrl</code>",
      "Resolved via <code>oxc_esm</code>/<code>oxc_cjs</code> (with in-memory <code>tsconfig</code> fallback) and queued in the BFS project worklist.",
    ],
  ]
)}

${h2("Scope analysis, capture unboxing, and cell promotion fixpoint")}
<p>
  BEAM terms are immutable, whereas JavaScript closures can observe and mutate variables in enclosing
  lexical scopes. Boxing every captured variable into an ETS heap cell (<code>{ts_cell, Ref}</code>)
  would force an ETS lookup on every read of immutable constants, imported bindings, and helper
  functions captured by closures. <code>crates/sunbeam-frontend/src/scope.rs</code> avoids this by
  tracking capture mutability precisely across two stages.
</p>

${h3("1. Immutable capture unboxing during lowering")}
<p>
  Each active function on <code>ModuleLowerer::func_stack</code> owns a <code>FuncBuilder</code> that
  maintains three per-local bitsets: <code>initialized_locals</code>, <code>captured_locals</code>,
  and <code>mutated_locals</code>:
</p>
<ul>
  <li>
    When a variable completes its one-time initialization before any inner closure captures it,
    <code>mark_initialized(lid)</code> records it in <code>initialized_locals</code>.
  </li>
  <li>
    When an inner function reads an outer local via <code>resolve_name</code>,
    <code>mark_captured(lid)</code> checks <code>!initialized_locals.contains(&amp;lid) || mutated_locals.contains(&amp;lid)</code>.
    If the variable is already initialized and unmutated, <code>is_cell</code> remains
    <code>false</code>: the raw BEAM value is placed directly in the closure's <code>EnvTuple</code>
    and read via <code>IrExprKind::Capture(cid)</code> with zero ETS access.
  </li>
  <li>
    If the variable has not yet been initialized (for example, a hoisted recursive function or forward
    <code>let</code>/<code>const</code> reference) or is written via <code>resolve_name_for_write</code>
    (assignment, compound assignment, <code>++</code>/<code>--</code>, destructuring target, or
    <code>var</code> inside a loop), <code>is_cell</code> flips to <code>true</code>.
  </li>
  <li>
    Arrow functions resolve <code>this</code> and <code>arguments</code> through
    <code>resolve_this</code> and <code>resolve_arguments</code>, walking outward to the nearest
    non-arrow function and threading <code>CaptureSource::ParentThis</code> or a hidden
    <code>__tsb_arguments</code> local down through <code>CaptureSource::ParentCapture</code> chains.
  </li>
</ul>

${h3("2. Sibling-mutation fixpoint reconciliation")}
<p>
  Single-pass lowering can finish an inner closure before a later sibling closure or statement mutates
  the shared variable:
</p>

${codeBlock(
`let count = 0;
const read = () => count;   // lowered first: count looks immutable (Capture)
const inc  = () => ++count; // lowered second: promotes count to is_cell = true`,
  "ts"
)}

<p>
  When <code>FuncBuilder::finish</code> closes a function, it rewrites any promoted local inside that
  function from <code>Local</code> to <code>CellLocal</code> and <code>Capture</code> to
  <code>CellCapture</code>. After every function in the module is lowered,
  <code>reconcile_module_cell_captures(&amp;mut functions, &amp;self.func_parents)</code> runs a
  module-wide fixpoint loop:
</p>

${codeBlock(
`loop until !changed:
  for each function f with parent p:
    for each capture c of f where !c.is_cell:
      parent_is_cell = match c.source:
        ParentLocal(lid)   => p.locals[lid].is_cell
        ParentCapture(cid) => p.captures[cid].is_cell
        ParentThis         => false
      if parent_is_cell:
        c.is_cell = true
        dirty[f] = true
        changed = true

for each dirty function f:
  rewrite Capture(cid) -> CellCapture(cid) in params defaults and body`,
  "text"
)}

<p>
  Because the fixpoint propagates transitively across arbitrarily deep nested closures, sibling
  closures such as <code>read</code> and <code>inc</code> above always agree on whether a capture
  slot holds an unboxed value or a shared <code>{ts_cell, Ref}</code>.
</p>

${h2("CommonJS require_map, circular imports, and JSON modules")}
<p>
  For CommonJS modules (<code>ModuleFormat::Cjs</code>), <code>ModuleLowerer::lower_program</code>
  binds <code>exports</code>, <code>module</code>, <code>__filename</code>, and
  <code>__dirname</code> as mutable root-scope locals initialized from
  <code>ExportsObject</code>, <code>ModuleObject</code>, <code>CjsFilename</code>, and
  <code>CjsDirname</code>. This mirrors Node.js's CJS function wrapper so idioms such as
  <code>exports = module.exports = fn</code> work faithfully.
</p>
<ul>
  <li>
    <strong>Static <code>require_map</code></strong>: Whenever the lowerer encounters a string-literal
    <code>require("spec")</code>, <code>require.resolve("spec")</code>, or
    <code>createRequire(...)("spec")</code>, it resolves the specifier with <code>resolve_cjs</code>,
    enqueues any discovered local file into the BFS project queue, and appends
    <code>(spec, ImportSource)</code> to <code>IrModule::require_map</code>. Codegen embeds
    <code>require_map</code> as a constant literal passed to <code>sunbeam_rt:cjs_init/3</code>.
    Unresolved optional dependencies (such as <code>try { require("bufferutil") } catch {}</code>)
    are intentionally omitted from <code>require_map</code> so runtime <code>cjs_require/2</code>
    throws an <code>Error</code> with <code>code = "MODULE_NOT_FOUND"</code> instead of aborting the
    build.
  </li>
  <li>
    <strong>Circular imports</strong>: The BFS worklist in <code>compile_project</code> tracks
    canonicalized file paths in a <code>visited</code> set, terminating immediately on cycles while
    recording the deterministic <code>module_atom</code> edge. At runtime,
    <code>sunbeam_rt:import_mod/1</code> registers <code>{ModAtom, loading, ExportsObj, ModuleObj}</code>
    in ETS before calling <code>'__sunbeam_init'/0</code>, so circular importers receive the live
    <code>ModuleObj.exports</code> reference.
  </li>
  <li>
    <strong>Large <code>.json</code> modules</strong>: Files ending in <code>.json</code> (for
    example, <code>node_modules/mime-db/db.json</code>) bypass OXC and are lowered by
    <code>lower_json_module</code>. After validating syntax with <code>serde_json</code> at compile
    time, the module emits a single <code>IrExprKind::JsonLiteral(raw_source)</code> assigned to
    <code>module.exports</code>. Codegen stores the UTF-8 JSON bytes as one compressed literal in the
    BEAM <code>LitT</code> chunk and parses it once at module load via
    <code>sunbeam_js:json_parse/1</code>, avoiding massive object-construction bytecode and stack frames.
  </li>
</ul>

${h2("IR structural validation")}
<p>
  Every lowered module passes through <code>sunbeam_ir::validate_module(&amp;IrModule)</code> before
  reaching codegen. Validation enforces six structural invariants and returns typed
  <code>IrValidationError</code> variants on violation:
</p>

${table(
  ["Check", "Error Variant", "Invariant Enforced"],
  [
    [
      "Non-empty atom",
      "<code>EmptyModuleAtom</code>",
      "<code>module.module_atom</code> is non-empty.",
    ],
    [
      "BEAM atom length",
      "<code>ModuleAtomTooLong</code>",
      "<code>module.module_atom.len() &lt;= 255</code> bytes (OTP atom table limit).",
    ],
    [
      "Init function bounds",
      "<code>InvalidInitFn</code>",
      "<code>module.init_fn.0 &lt; module.functions.len()</code>.",
    ],
    [
      "Dense function IDs",
      "<code>MismatchedFuncId</code>",
      "<code>functions[idx].id == FuncId(idx)</code> for every function.",
    ],
    [
      "Unique local names",
      "<code>DuplicateBeamName</code>",
      "Every function in <code>module.functions</code> has a distinct <code>beam_name</code>.",
    ],
    [
      "Dense local &amp; capture IDs",
      "<code>MismatchedLocalId</code> / <code>MismatchedCaptureId</code>",
      "<code>locals[i].id == LocalId(i)</code> and <code>captures[i].id == CaptureId(i)</code>.",
    ],
  ]
)}

${admonition(
  "tip",
  "Inspecting the IR without emitting bytecode",
  `<p>Run <code>sb check &lt;entry&gt;</code> to execute the full OXC parse, TypeScript/JSX transform, module graph resolution, capture reconciliation, and <code>validate_module</code> pipeline without invoking BEAM codegen or <code>erlc</code>.</p>`
)}
`,
};
