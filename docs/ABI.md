# `sunbeam` ABI & Runtime Specification (OTP 29)

This document is the authoritative contract between:
- `sunbeam-ir` (Intermediate Representation)
- `sunbeam-beam` (BEAM Bytecode Emitter)
- `sunbeam-frontend` (OXC TypeScript/JavaScript Frontend)
- `sunbeam-codegen` & `sunbeam-cli` (IR -> BEAM Codegen & Build Driver)
- `runtime/erl/core/` (`sunbeam_rt`, `sunbeam_js`, `sunbeam_builtins`, `sunbeam_otp`, `sunbeam_event_loop`)
- `runtime/erl/node/` (`sunbeam_node_registry` & full Node.js stdlib)
- `runtime/erl/beam/` (`sunbeam_std_registry` & first-class TypeScript BEAM/OTP stdlib)

Target VM: **Erlang/OTP 29**.

---

## 1. BEAM Module Naming & Required Exports

### 1.1 Deterministic Module Atom Name
Every compiled TypeScript/JavaScript source file compiles to a single `.beam` file whose Erlang module atom is deterministically computed by `sunbeam_ir::module_atom_name(rel_path)`:

```text
sunbeam$mod$<sanitized_rel_path>_<fnv1a32_hex8>
```

Algorithm:
1. Normalize path separators `\` -> `/`, strip leading `./` and `/`.
2. Compute 32-bit FNV-1a hash of the normalized UTF-8 string (`offset = 0x811c9dc5`, `prime = 0x01000193`), formatted as 8 lowercase hex digits.
3. Replace any character outside `[A-Za-z0-9_]` with `_`, truncate to at most 80 bytes, strip trailing `_` (fallback `"mod"` if empty).
4. Join as `sunbeam$mod$<sanitized>_<hash8>`.

Example: `src/utils/math.ts` -> `'sunbeam$mod$src_utils_math_ts_3a9f1c2e'` (saved as `sunbeam$mod$src_utils_math_ts_3a9f1c2e.beam`).

### 1.2 Required Exported Functions on Every Compiled TS/JS Module
Every compiled `.beam` module MUST export:

| Function | Arity | Semantics |
|---|---|---|
| `'__sunbeam_init'` | 0 | Evaluates module top-level code. Calls `sunbeam_rt:module_exports(?MODULE)` / `module_object(?MODULE)`, runs top-level body, and returns `sunbeam_rt:finish_module(?MODULE)`. |
| `'__sunbeam_exports'` | 0 | Returns the memoized module exports object by tail-calling `sunbeam_rt:import_mod(?MODULE)`. |
| `'__sunbeam_main'` | 0 | Runs this module as the CLI entrypoint by tail-calling `sunbeam_rt:run_entry(?MODULE)`. |
| `module_info` | 0 | Standard Erlang metadata: tail-calls `erlang:get_module_info(?MODULE)`. |
| `module_info` | 1 | Standard Erlang metadata: tail-calls `erlang:get_module_info(?MODULE, Key)`. |

### 1.3 Module Initialization, Circular Imports & CommonJS (`require`)
1. `sunbeam_rt:import_mod(ModAtom)` looks up `ModAtom` in the `public` ETS table `sunbeam_modules`.
2. If found in state `loaded`, it returns the cached exports object. If found in state `loading` (circular ESM or CJS import), it returns the live `sunbeam_js:get_prop(ModuleObj, <<"exports">>)` (so partial `exports` or reassigned `module.exports` is immediately visible to circular importers!).
3. Otherwise it allocates:
   - `ExportsObj = sunbeam_js:new_object()`
   - `ModuleObj = sunbeam_js:new_object([{<<"exports">>, ExportsObj}, {<<"loaded">>, false}])`
   stores `{ModAtom, loading, ExportsObj, ModuleObj}` in ETS, and calls `ModAtom:'__sunbeam_init'()`.
4. At the start of `'__sunbeam_init'/0`, codegen calls:
   ```erlang
   sunbeam_rt:cjs_init(?MODULE, SourcePathBin, RequireMapList)
   ```
   (where `RequireMapList` is a constant ETF literal `[{SpecBin, Target}, ...]`, with `Target :: {mod, ModAtom, ResolvedPathBin} | {node, BareSpecBin} | {sunbeam, SpecBin} | {otp, OtpModAtom} | {extern, ExtModAtom, ResolvedPathBin}`).
   This records `__filename`, `__dirname`, the per-module specifier table, and populates `ModuleObj.id`, `ModuleObj.filename`, and `require.cache[SourcePathBin] = ModuleObj`.
5. Inside `'__sunbeam_init'/0` (and inside any nested function / `if` / `try` block):
   - ESM exports mutate `ExportsObj`; CJS code may mutate `exports` or reassign `module.exports = fn`.
   - `require(expr)` calls `sunbeam_rt:cjs_require(ExprVal, ?MODULE)` (and `sunbeam_rt:require/2` delegates to `cjs_require/2`).
   - `require.resolve(expr)` calls `sunbeam_rt:cjs_resolve(ExprVal, ?MODULE)`.
   - First-class `require` references call `sunbeam_rt:cjs_require_fn(?MODULE)` which returns a callable `{ts_fn, Ref}` with own properties `.resolve`, `.cache`, `.main`.
   - `__filename` / `__dirname` call `sunbeam_rt:cjs_filename(?MODULE)` / `sunbeam_rt:cjs_dirname(?MODULE)`.
   - If a specifier is not found in `RequireMapList` and is not a Node builtin or `otp:*` module (e.g. an optional dependency inside `try { require('bufferutil') } catch {}`), `cjs_require/2` and `cjs_resolve/2` throw a JS `Error` `{ts_err, Ref}` with own property `code = <<"MODULE_NOT_FOUND">>`.
6. At the end of `'__sunbeam_init'/0`, `sunbeam_rt:cjs_finish(?MODULE)` (or `finish_module(?MODULE)`) sets `ModuleObj.loaded = true`, reads `FinalExports = sunbeam_js:get_prop(ModuleObj, <<"exports">>)`, stores `{ModAtom, loaded, FinalExports, ModuleObj}` in ETS, and returns `FinalExports`.

### 1.4 JSON Modules (`.json`)
Large `.json` files imported via `require("./db.json")` or `import pkg from "./package.json"` (such as `node_modules/mime-db/db.json`) compile to a single `IrExprKind::JsonLiteral(RawJson)` emitted as a UTF-8 binary literal in `LitT` and parsed at module init via `sunbeam_js:json_parse(JsonBin)`.

---

## 2. JavaScript Value Representation (`JsVal`)

Every JavaScript value is a valid Erlang term:

### 2.1 Primitives
| JS Value | Erlang Term |
|---|---|
| `undefined` | `undefined` (atom) |
| `null` | `null` (atom) |
| `true` / `false` | `true` / `false` (atoms) |
| Finite Number | BEAM `integer()` or `float()` |
| `NaN` | `{ts_num, nan}` |
| `+Infinity` | `{ts_num, inf}` |
| `-Infinity` | `{ts_num, neg_inf}` |
| String | UTF-8 BEAM `binary()` (e.g. `<<"hello">>`) |
| BigInt | `{ts_bigint, Int}` where `Int :: integer()` (arbitrary precision) |
| Symbol | `{ts_sym, Id, Desc}` where `Desc :: binary() \| undefined` |

**Well-known Symbol IDs** (deterministic atoms usable across all BEAM processes):
- `iterator` (`Symbol.iterator`)
- `async_iterator` (`Symbol.asyncIterator`)
- `to_string_tag` (`Symbol.toStringTag`)
- `to_primitive` (`Symbol.toPrimitive`)
- `has_instance` (`Symbol.hasInstance`)
- `species` (`Symbol.species`)
- `is_concat_spreadable` (`Symbol.isConcatSpreadable`)
- `match`, `replace`, `search`, `split`, `unscopables`, `dispose`, `async_dispose`
- Global `Symbol.for(KeyBin)` -> `{ts_sym, {global, KeyBin}, KeyBin}`
- Local `Symbol(Desc)` -> `{ts_sym, UniquePositiveInt, Desc}`

### 2.2 Mutable ETS Heap References
All mutable JS values live in a `public`, `{read_concurrency, true}`, `{write_concurrency, true}` ETS table `sunbeam_heap` keyed by `Ref :: pos_integer()` (`erlang:unique_integer([positive])`). Because the ETS table is `public`, lightweight BEAM processes (for `async`/`await`, generators, HTTP/TCP handlers, `worker_threads`) share JS objects seamlessly.

| JS Type | Tagged Ref |
|---|---|
| Plain Object / Instance / Prototype / Namespace | `{ts_obj, Ref}` |
| Array | `{ts_arr, Ref}` |
| Function / Closure / Class / Native Fn / OTP Fn | `{ts_fn, Ref}` |
| Mutable Captured Variable Cell | `{ts_cell, Ref}` |
| Promise | `{ts_promise, Ref}` |
| Node `Buffer` / `ArrayBuffer` / `DataView` | `{ts_buf, Ref}` |
| TypedArray (`Uint8Array`, `Int32Array`, `Float64Array`, ...) | `{ts_typed_arr, Ref}` |
| `Map` / `WeakMap` | `{ts_map, Ref}` |
| `Set` / `WeakSet` | `{ts_set, Ref}` |
| `RegExp` | `{ts_regexp, Ref}` |
| `Date` | `{ts_date, Ref}` |
| Generator / AsyncGenerator | `{ts_gen, Ref}` |
| `Error` (and subclasses) | `{ts_err, Ref}` |
| `Proxy` | `{ts_proxy, Ref}` |

All heap ref types (except `ts_cell`) support property access (`get_prop`, `set_prop`, `del_prop`, `has_prop`) and prototype chains (e.g., functions can have static properties and `.prototype`; arrays can have custom properties; errors have `.name`, `.message`, `.stack`).

### 2.3 OTP / Erlang Interop Values
| Interop Value | Erlang Term | JS Behavior |
|---|---|---|
| Explicit Erlang Atom | `{ts_otp_atom, Atom}` | Passes as raw `Atom` to OTP/extern; `.toString()` / `==` string friendly |
| Explicit Erlang Tuple | `{ts_otp_tuple, Tuple}` | Array-like (`t[0]`, `t.length`, iterable/destructurable); passes as raw `Tuple` to OTP/extern |
| Explicit Erlang Charlist | `{ts_otp_charlist, List}` | Passes as raw Erlang charlist `List` to OTP/extern |
| Explicit Raw Binary | `{ts_otp_bin, Bin}` | Passes as raw Erlang binary `Bin` to OTP/extern |
| Explicit Raw List | `{ts_otp_list, List}` | Passes as raw Erlang list `List` to OTP/extern |
| Native BEAM Handles | `pid()`, `reference()`, `port()` | Passed through untouched as opaque `JsVal` |

---

## 3. Uniform Function Calling Convention

### 3.1 Compiled JS Function Signature
Every compiled JS function in a `.beam` module has Erlang arity **3**:

```erlang
'__fn_<id>'(This :: JsVal, ArgsList :: [JsVal], EnvTuple :: tuple()) -> JsVal
```

- `This` (`x0`): Receiver `this` value. Arrow functions ignore `x0` and read their lexically captured `this` from `EnvTuple`.
- `ArgsList` (`x1`): Proper Erlang list `[Arg0, Arg1, ...]` of `JsVal`.
- `EnvTuple` (`x2`): Erlang tuple `{Cap0, Cap1, ...}` (or `{}` when empty). Mutable captured variables are stored as `{ts_cell, Ref}` inside `EnvTuple`.

### 3.2 Closures (`make_fun3`) & Formal Arity (`fn.length`)
To create a JS function value `{ts_fn, Ref}`:
1. Emit a `FunT` entry referencing local `'__fn_<id>'/3` with `arity = 3` (total arity) and `num_free = 1`.
2. Emit `make_fun3` with free-var list `{list, [EnvTuple]}`. OTP 29 returns a native 2-arity BEAM closure `Fun2 :: fun((This, ArgsList) -> JsVal)` which automatically unpacks `EnvTuple` into `x2` on every call!
3. Wrap it via `sunbeam_rt:make_fn(Fun2, NameBin, ArityInt, KindAtom)` (or optional 5-arity `sunbeam_rt:make_fn(Fun2, NameBin, ArityInt, KindAtom, MetaMap)`) where:
   - `ArityInt :: non_neg_integer()` MUST be the ECMAScript **formal parameter count** (number of parameters before the first default parameter or `...rest` parameter). `sunbeam_rt` sets `<<"length">> => ArityInt` as a non-writable, non-enumerable, configurable own property on `{ts_fn, Ref}`. (Express relies on `fn.length === 4` to distinguish 4-arg error middleware `(err, req, res, next)` from 3-arg middleware!)
   - `KindAtom :: regular | arrow | async | generator | async_generator | class | method`
4. Every `{ts_fn, Ref}` is a full mutable JS object: it supports `Object.setPrototypeOf(fn, proto)`, `Object.getPrototypeOf(fn)`, `Object.defineProperty(fn, k, desc)`, custom own properties, `instanceof`, `for..in`, and `Function.prototype.{call,apply,bind,toString}` (required by Express's `app = express()` function-object pattern).

Alternatively, `sunbeam_rt:make_fn_mfa(ModAtom, FunAtom, EnvTuple, NameBin, ArityInt, KindAtom)` is also supported.

### 3.3 Function Invocation Semantics (`sunbeam_rt:call/3`)
When `sunbeam_rt:call(FnVal, ThisVal, ArgsList)` is called:
- If `Kind == regular` or `method` or `arrow` or `class`: invokes `Fun2(EffectiveThis, ArgsList)` synchronously and returns `JsVal`.
- If `Kind == async`: automatically spawns via `sunbeam_rt:async_spawn(fun() -> Fun2(EffectiveThis, ArgsList) end)` and immediately returns `{ts_promise, Ref}`!
- If `Kind == generator`: automatically creates a coroutine via `sunbeam_rt:gen_create(fun() -> Fun2(EffectiveThis, ArgsList) end)` and immediately returns `{ts_gen, Ref}`!
- If `Kind == async_generator`: automatically creates an async coroutine via `sunbeam_rt:async_gen_create(fun() -> Fun2(EffectiveThis, ArgsList) end)` and immediately returns `{ts_gen, Ref}`!
- If `FnVal` is a native runtime/Node/OTP function: dispatches directly to the Erlang implementation.
- If `FnVal` is not callable: throws a JS `TypeError`.

---

## 4. Exception Handling Convention

- JS `throw Val` calls `sunbeam_rt:throw_js(Val)`, which executes:
  ```erlang
  erlang:throw({ts_throw, Val})
  ```
- Compiled `try / catch / finally` emits real BEAM `try`, `try_end`, `try_case`, `try_case_end` instructions.
- On entering `try_case`:
  - `x0` = exception class (`throw | error | exit`)
  - `x1` = exception reason
  - `x2` = raw BEAM stacktrace
  - Codegen calls `sunbeam_rt:catch_error(x0, x1, x2)` -> returns the JS exception `JsVal` (unwrapping `{ts_throw, Val}` to `Val`, or wrapping raw Erlang errors into a JS `{ts_err, Ref}`).
  - In a `try / finally` block, codegen saves `{x0, x1, x2}` across the `finally` body and calls `sunbeam_rt:rethrow(Class, Reason, Stacktrace)` if `finally` completes normally.

---

## 5. Async/Await & Generators Protocol

### 5.1 Async/Await
- Every `async` function runs its body in a lightweight BEAM process created by `sunbeam_rt:async_spawn/1`, which returns `{ts_promise, PRef}`.
- Inside an `async` body, `await Expr` compiles to a single call:
  `sunbeam_rt:await(ExprVal)`
  - Awaits settlement of `ExprVal` (if Promise/thenable) or yields once if non-thenable.
  - On fulfillment: returns the resolved `JsVal`.
  - On rejection: calls `sunbeam_rt:throw_js(Reason)` so native BEAM `try/catch` catches rejected promises!
- If the async process returns normally with `Val`, `PRef` resolves with `Val`. If it throws `{ts_throw, Err}`, `PRef` rejects with `Err`.

### 5.2 Generators (`function*`) & Async Generators (`async function*`)
- `sunbeam_rt:gen_create/1` spawns a suspended BEAM coroutine process and returns `{ts_gen, GRef}`.
- Calling `gen.next(Arg)` resumes the coroutine; inside the generator body:
  - `yield Expr` calls `sunbeam_rt:gen_yield(ExprVal)` -> sends `{yielded, ExprVal}` to caller and waits for next `{next, V}` (returns `V`), `{throw, E}` (calls `sunbeam_rt:throw_js(E)`), or `{return, R}` (throws internal `{ts_gen_return, R}` so `finally` blocks run cleanly!).
  - `yield* Iterable` calls `sunbeam_rt:gen_yield_star(Iterable)` -> delegates iteration and returns the sub-iterator's return value.
- `async_gen_create/1` works identically, wrapping each step result `{value, done}` in a Promise and supporting `Symbol.asyncIterator`.

---

## 6. Module Loading, OTP Bindings & `.erl` Externs

| Import Kind | TS Example | Runtime Call |
|---|---|---|
| Relative / Package TS/JS | `import { x } from "./util"` | `sunbeam_rt:import_mod('sunbeam$mod$...')` |
| Node.js Stdlib | `import fs from "node:fs"` or `"fs"` | `sunbeam_rt:import_node(<<"fs">>)` |
| `sunbeam` BEAM/OTP Stdlib | `import { defineServer, GenServer } from "sunbeam"` (or `"sunbeam"`) | `sunbeam_rt:import_sunbeam(<<"sunbeam">>)` |
| OTP Library | `import * as lists from "otp:lists"` | `sunbeam_rt:import_otp(lists)` |
| `.erl` Extern | `import * as kv from "./kv_server.erl"` | `sunbeam_rt:import_extern(kv_server)` |
| Dynamic Import | `await import(expr)` | `sunbeam_rt:dynamic_import(ExprVal, ?MODULE)` |
| CommonJS `require` | `require(expr)` | `sunbeam_rt:require(ExprVal, ?MODULE)` |

### 6.1 OTP & `.erl` Marshaling (`sunbeam_otp`)
- `import_otp(ModAtom)` and `import_extern(ModAtom)` ensure `ModAtom` is loaded via `code:ensure_loaded/1`, inspect `ModAtom:module_info(exports)`, and return a JS module object where every exported Erlang function (dispatching across all exported arities!) is callable from TypeScript.
- **Special module `"otp:interop"`**: exposes `atom(s)`, `tuple(...args)`, `charlist(s)`, `binary(s)`, `list(...args)`, `isTuple(v)`, `isAtom(v)`, `isPid(v)`, `isRef(v)`, `toErlang(v)`, `fromErlang(v)`, `receive(timeoutMs?)`, `send(pid, msg)`, `self()`, `spawn(fn)`, `spawnLink(fn)`, `listModules()`.
- **JS -> Erlang**:
  - `integer()` / `float()` -> unchanged
  - `true` / `false` / `null` / `undefined` -> atoms
  - `binary()` (JS string) -> UTF-8 binary
  - `{ts_arr, Ref}` -> Erlang proper list (recursively marshaled)
  - `{ts_obj, Ref}` -> Erlang map (string binary keys -> values, recursively marshaled)
  - `{ts_buf, Ref}` / `{ts_typed_arr, Ref}` -> Erlang binary
  - `{ts_bigint, I}` -> Erlang integer `I`
  - `{ts_otp_atom, A}` -> atom `A`
  - `{ts_otp_tuple, T}` -> tuple `T`
  - `{ts_otp_charlist, L}` -> charlist `L`
  - `{ts_otp_bin, B}` -> binary `B`
  - `{ts_otp_list, L}` -> list `L`
  - `{ts_fn, Ref}` -> Erlang `fun` matching the target function's expected arity (defaulting to the JS function's `.length` arity, supporting 0..8 args!), invoking `sunbeam_rt:call/3` and marshaling args from Erlang and return value back to Erlang!
  - `pid()`, `reference()`, `port()` -> unchanged
- **Erlang -> JS**:
  - `integer()` / `float()` -> JS number
  - `true` / `false` / `null` / `undefined` -> JS primitives
  - `atom()` (other atoms, e.g. `ok`, `error`, `undefined` excluded) -> `{ts_otp_atom, Atom}` (NOTE: `sunbeam_js` supports string equality/coercion & `.toString()` on `{ts_otp_atom, Atom}` so `atom === "ok"` or `String(res)` and `otp.atom("ok")` work ergonomically; see `sunbeam_otp` spec below)
  - `binary()` -> UTF-8 JS string `binary()` (or `{ts_otp_bin, Bin}` if non-UTF8)
  - `list()` -> `{ts_arr, Ref}` (proper list recursively marshaled)
  - `map()` -> `{ts_obj, Ref}` (keys converted to string binaries, values recursively marshaled)
  - `tuple()` -> `{ts_otp_tuple, Tuple}` (supports `t[0]`, `t[1]`, `t.length`, `Symbol.iterator` destructuring `const [tag, val] = res`, `t.toArray()`)
  - `pid()`, `reference()`, `port()` -> unchanged

---

## 7. Complete Runtime Function Signature Contract

Every `{Module, Function, Arity}` below MUST be exported by `runtime/erl/core/` (or `runtime/erl/node/`) and called identically by `crates/sunbeam-codegen/`.

### 7.1 `sunbeam_rt`
```erlang
%% VM lifecycle
sunbeam_rt:init() -> ok.
sunbeam_rt:run_entry(ModAtom :: atom()) -> no_return().

%% Module system & CommonJS
sunbeam_rt:module_exports(ModAtom :: atom()) -> JsVal.
sunbeam_rt:module_object(ModAtom :: atom()) -> JsVal.
sunbeam_rt:finish_module(ModAtom :: atom()) -> JsVal.
sunbeam_rt:cjs_init(ModAtom :: atom(), RequireMap :: [{binary(), term()}]) -> ok.
sunbeam_rt:cjs_init(ModAtom :: atom(), SourcePathBin :: binary(), RequireMap :: [{binary(), term()}]) -> ok.
sunbeam_rt:cjs_require(SpecVal :: JsVal, ImporterMod :: atom()) -> JsVal.
sunbeam_rt:cjs_resolve(SpecVal :: JsVal, ImporterMod :: atom()) -> binary().
sunbeam_rt:cjs_require_fn(ImporterMod :: atom()) -> JsVal.
sunbeam_rt:cjs_filename(ModAtom :: atom()) -> binary().
sunbeam_rt:cjs_dirname(ModAtom :: atom()) -> binary().
sunbeam_rt:cjs_finish(ModAtom :: atom()) -> JsVal.
sunbeam_rt:import_mod(ModAtom :: atom()) -> JsVal.
sunbeam_rt:import_node(SpecBin :: binary()) -> JsVal.
sunbeam_rt:import_sunbeam(SpecBin :: binary()) -> JsVal.
sunbeam_rt:import_otp(ModAtom :: atom()) -> JsVal.
sunbeam_rt:import_extern(ModAtom :: atom()) -> JsVal.
sunbeam_rt:reload_module(ModAtom :: atom()) -> JsVal.
sunbeam_rt:dynamic_import(SpecVal :: JsVal, ImporterMod :: atom()) -> JsVal. % Promise
sunbeam_rt:require(SpecVal :: JsVal, ImporterMod :: atom()) -> JsVal.
sunbeam_rt:reexport_all(TargetExports :: JsVal, SourceExports :: JsVal) -> ok.
sunbeam_rt:meta_url(PathBin :: binary()) -> binary().

%% Globals
sunbeam_rt:global_this() -> JsVal.
sunbeam_rt:get_global(NameBin :: binary()) -> JsVal.
sunbeam_rt:set_global(NameBin :: binary(), Val :: JsVal) -> JsVal.
sunbeam_rt:typeof_global(NameBin :: binary()) -> binary().

%% Mutable closure cells
sunbeam_rt:cell_new(InitVal :: JsVal) -> {ts_cell, integer()}.
sunbeam_rt:cell_get(Cell :: {ts_cell, integer()}) -> JsVal.
sunbeam_rt:cell_set(Cell :: {ts_cell, integer()}, Val :: JsVal) -> JsVal.

%% Functions, calls, construction, super
sunbeam_rt:make_fn(BeamFun2 :: fun((JsVal, [JsVal]) -> JsVal), NameBin :: binary(), Arity :: non_neg_integer(), Kind :: atom()) -> JsVal.
sunbeam_rt:make_fn(BeamFun2 :: fun((JsVal, [JsVal]) -> JsVal), NameBin :: binary(), Arity :: non_neg_integer(), Kind :: atom(), Meta :: map()) -> JsVal.
sunbeam_rt:make_fn_mfa(Mod :: atom(), Fun :: atom(), Env :: tuple(), NameBin :: binary(), Arity :: non_neg_integer(), Kind :: atom()) -> JsVal.
sunbeam_rt:call(FnVal :: JsVal, ThisVal :: JsVal, ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:call0(FnVal :: JsVal, ThisVal :: JsVal) -> JsVal.
sunbeam_rt:call1(FnVal :: JsVal, ThisVal :: JsVal, A1 :: JsVal) -> JsVal.
sunbeam_rt:call2(FnVal :: JsVal, ThisVal :: JsVal, A1 :: JsVal, A2 :: JsVal) -> JsVal.
sunbeam_rt:call3(FnVal :: JsVal, ThisVal :: JsVal, A1 :: JsVal, A2 :: JsVal, A3 :: JsVal) -> JsVal.
sunbeam_rt:call_method(ObjVal :: JsVal, KeyVal :: JsVal, ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:call_method0(ObjVal :: JsVal, KeyVal :: JsVal) -> JsVal.
sunbeam_rt:call_method1(ObjVal :: JsVal, KeyVal :: JsVal, A1 :: JsVal) -> JsVal.
sunbeam_rt:call_method2(ObjVal :: JsVal, KeyVal :: JsVal, A1 :: JsVal, A2 :: JsVal) -> JsVal.
sunbeam_rt:call_method3(ObjVal :: JsVal, KeyVal :: JsVal, A1 :: JsVal, A2 :: JsVal, A3 :: JsVal) -> JsVal.
sunbeam_rt:construct(CtorVal :: JsVal, ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:construct_super(SuperCtor :: JsVal, ThisVal :: JsVal, ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:call_super_method(SuperClass :: JsVal, ThisVal :: JsVal, KeyVal :: JsVal, ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:get_super_prop(SuperClass :: JsVal, ThisVal :: JsVal, KeyVal :: JsVal) -> JsVal.
sunbeam_rt:set_super_prop(SuperClass :: JsVal, ThisVal :: JsVal, KeyVal :: JsVal, Val :: JsVal) -> JsVal.
sunbeam_rt:make_arguments(ArgsList :: [JsVal]) -> JsVal.
sunbeam_rt:arg_at(ArgsList :: [JsVal], Index :: non_neg_integer()) -> JsVal.
sunbeam_rt:rest_args(ArgsList :: [JsVal], StartIndex :: non_neg_integer()) -> JsVal.
sunbeam_rt:new_target() -> JsVal.

%% Exceptions
sunbeam_rt:throw_js(Val :: JsVal) -> no_return().
sunbeam_rt:catch_error(Class :: atom(), Reason :: term(), Stack :: list()) -> JsVal.
sunbeam_rt:rethrow(Class :: atom(), Reason :: term(), Stack :: list()) -> no_return().
sunbeam_rt:make_error(TypeBin :: binary(), MsgBin :: binary()) -> JsVal.

%% Async / Await / Generators
sunbeam_rt:async_spawn(Thunk :: fun(() -> JsVal)) -> JsVal. % Promise
sunbeam_rt:await(Val :: JsVal) -> JsVal.
sunbeam_rt:gen_create(Thunk :: fun(() -> JsVal)) -> JsVal. % Generator
sunbeam_rt:async_gen_create(Thunk :: fun(() -> JsVal)) -> JsVal. % AsyncGenerator
sunbeam_rt:gen_yield(Val :: JsVal) -> JsVal.
sunbeam_rt:gen_yield_star(Iterable :: JsVal) -> JsVal.
```

### 7.2 `sunbeam_js`
```erlang
%% Construction
sunbeam_js:new_object() -> JsVal.
sunbeam_js:new_object(Pairs :: [{JsVal, JsVal}]) -> JsVal.
sunbeam_js:new_array() -> JsVal.
sunbeam_js:new_array(Elems :: [JsVal]) -> JsVal.
sunbeam_js:new_regexp(PatternBin :: binary(), FlagsBin :: binary()) -> JsVal.
sunbeam_js:new_bigint(Val :: binary() | integer()) -> {ts_bigint, integer()}.
sunbeam_js:json_parse(JsonBin :: binary()) -> JsVal.

%% Object / Array / Spread / Destructuring helpers
sunbeam_js:define_getter(Obj :: JsVal, Key :: JsVal, Fn :: JsVal) -> JsVal.
sunbeam_js:define_setter(Obj :: JsVal, Key :: JsVal, Fn :: JsVal) -> JsVal.
sunbeam_js:array_push(Arr :: JsVal, Val :: JsVal) -> JsVal.
sunbeam_js:array_push_spread(Arr :: JsVal, Iterable :: JsVal) -> JsVal.
sunbeam_js:array_push_hole(Arr :: JsVal) -> JsVal.
sunbeam_js:object_assign_spread(Target :: JsVal, Src :: JsVal) -> JsVal.
sunbeam_js:object_rest(Src :: JsVal, ExcludedKeys :: [JsVal]) -> JsVal.
sunbeam_js:array_rest(Iterable :: JsVal, StartIndex :: non_neg_integer()) -> JsVal.
sunbeam_js:spread_args(Parts :: [{val, JsVal} | {spread, JsVal}]) -> [JsVal].

%% Properties & Private fields
sunbeam_js:get_prop(Obj :: JsVal, Key :: JsVal) -> JsVal.
sunbeam_js:set_prop(Obj :: JsVal, Key :: JsVal, Val :: JsVal) -> JsVal.
sunbeam_js:del_prop(Obj :: JsVal, Key :: JsVal) -> boolean().
sunbeam_js:has_prop(Key :: JsVal, Obj :: JsVal) -> boolean().
sunbeam_js:get_private(Obj :: JsVal, BrandBin :: binary(), FieldBin :: binary()) -> JsVal.
sunbeam_js:set_private(Obj :: JsVal, BrandBin :: binary(), FieldBin :: binary(), Val :: JsVal) -> JsVal.
sunbeam_js:init_private(Obj :: JsVal, BrandBin :: binary(), FieldBin :: binary(), Val :: JsVal) -> JsVal.

%% Classes
sunbeam_js:create_class(NameBin :: binary(), CtorFn :: JsVal, SuperClass :: JsVal) -> JsVal.
sunbeam_js:define_method(ClassFn :: JsVal, Key :: JsVal, MethodFn :: JsVal, IsStatic :: boolean()) -> ok.
sunbeam_js:define_accessor(ClassFn :: JsVal, Key :: JsVal, Kind :: get | set, Fn :: JsVal, IsStatic :: boolean()) -> ok.

%% Operators & Coercions
sunbeam_js:add(A, B) -> JsVal.
sunbeam_js:sub(A, B) -> JsVal.
sunbeam_js:mul(A, B) -> JsVal.
sunbeam_js:div_op(A, B) -> JsVal.
sunbeam_js:rem_op(A, B) -> JsVal.
sunbeam_js:pow(A, B) -> JsVal.
sunbeam_js:bit_and(A, B) -> JsVal.
sunbeam_js:bit_or(A, B) -> JsVal.
sunbeam_js:bit_xor(A, B) -> JsVal.
sunbeam_js:bit_not(A) -> JsVal.
sunbeam_js:shl(A, B) -> JsVal.
sunbeam_js:shr(A, B) -> JsVal.
sunbeam_js:ushr(A, B) -> JsVal.
sunbeam_js:neg(A) -> JsVal.
sunbeam_js:pos(A) -> JsVal.
sunbeam_js:log_not(A) -> boolean().
sunbeam_js:eq(A, B) -> boolean().
sunbeam_js:neq(A, B) -> boolean().
sunbeam_js:strict_eq(A, B) -> boolean().
sunbeam_js:strict_neq(A, B) -> boolean().
sunbeam_js:lt(A, B) -> boolean().
sunbeam_js:lte(A, B) -> boolean().
sunbeam_js:gt(A, B) -> boolean().
sunbeam_js:gte(A, B) -> boolean().
sunbeam_js:typeof(A) -> binary().
sunbeam_js:instanceof(A, B) -> boolean().
sunbeam_js:to_bool(A) -> boolean().
sunbeam_js:to_number(A) -> JsVal.
sunbeam_js:to_string(A) -> binary().
sunbeam_js:is_nullish(A) -> boolean().
sunbeam_js:concat_template(Parts :: [JsVal]) -> binary().
sunbeam_js:tagged_template(TagFn :: JsVal, ThisVal :: JsVal, Cooked :: [binary() | undefined], Raw :: [binary()], Exprs :: [JsVal]) -> JsVal.

%% Iteration
sunbeam_js:for_in_keys(Obj :: JsVal) -> [binary()].
sunbeam_js:get_iterator(Iterable :: JsVal) -> term().
sunbeam_js:iter_next(Iter :: term()) -> {more, JsVal} | done.
sunbeam_js:iter_close(Iter :: term()) -> ok.
sunbeam_js:get_async_iterator(Iterable :: JsVal) -> term().
sunbeam_js:async_iter_next(AsyncIter :: term()) -> {more, JsVal} | done.
sunbeam_js:iter_take_rest(Iter :: term()) -> JsVal.
```

### 7.3 `sunbeam_node_registry` (in `runtime/erl/node/`)
```erlang
sunbeam_node_registry:import_node(SpecBin :: binary()) -> JsVal.
sunbeam_node_registry:install_globals(GlobalObj :: JsVal) -> ok.
sunbeam_node_registry:builtin_modules() -> [binary()].
sunbeam_node_registry:is_builtin(SpecBin :: binary()) -> boolean().
```

### 7.4 `sunbeam_otp` (in `runtime/erl/core/`)
```erlang
sunbeam_otp:import_otp(ModAtom :: atom()) -> JsVal.
sunbeam_otp:import_extern(ModAtom :: atom()) -> JsVal.
sunbeam_otp:to_erlang(JsVal) -> term().
sunbeam_otp:from_erlang(term()) -> JsVal.
```

### 7.5 `sunbeam_std_registry` & `sunbeam_std_hot_reload` (in `runtime/erl/beam/`)
```erlang
sunbeam_std_registry:import_sunbeam(SpecBin :: binary()) -> JsVal.
sunbeam_std_hot_reload:apply_remote_upgrade(Modules :: [{ModAtom :: atom(), File :: string(), BeamBin :: binary()}]) ->
    {ok, #{upgraded_modules := [atom()], upgraded_servers := non_neg_integer()}} | {error, term()}.
```

---

## 8. First-Class `sunbeam` BEAM/OTP Stdlib, Hot Code Reloading & Distributed Erlang (`disterl`)

### 8.1 Built-in `"sunbeam"` and `"sunbeam/*"` Modules (`runtime/erl/beam/`)
TypeScript projects import first-class OTP behaviors directly from `"sunbeam"` (or any subpath; legacy `"sunbeam"` / `"sunbeam/*"` aliases remain 100% supported) with zero `otp:interop` boilerplate (`types/sunbeam.d.ts` provides full TypeScript declarations):

| Specifier | Exports | Backing Erlang Module |
|---|---|---|
| `"sunbeam"` | Barrel re-export of all BEAM/OTP APIs below | `sunbeam_std_registry` |
| `"sunbeam/gen_server"` | `GenServer`, `defineServer`, `default` | `sunbeam_std_gen_server` (`-behaviour(gen_server)`) |
| `"sunbeam/supervisor"` | `Supervisor`, `DynamicSupervisor`, `default` | `sunbeam_std_supervisor` (`-behaviour(supervisor)`) |
| `"sunbeam/agent"` | `Agent`, `default` | `sunbeam_std_agent_task` |
| `"sunbeam/task"` | `Task` (`async`, `await`, `awaitMany`, `asyncStream`, `parallel`, `race`), `default` | `sunbeam_std_agent_task` |
| `"sunbeam/ets"` | `ETS`, `default` | `sunbeam_std_ets_reg` |
| `"sunbeam/registry"` | `Registry`, `default` | `sunbeam_std_ets_reg` |
| `"sunbeam/process"` | `Process`, `default` | `sunbeam_std_ets_reg` |
| `"sunbeam/cluster"` | `Cluster` (`Strategy`, `pg*`, `broadcastCall`), `default` | `sunbeam_std_cluster` (`libcluster`-style strategies + `pg`) |
| `"sunbeam/hot_reload"` | `HotReload`, `default` | `sunbeam_std_hot_reload` |
| `"sunbeam/pubsub"` | `PubSub`, `default` | `sunbeam_std_pubsub` (cluster-wide topic pubsub over OTP `pg`) |
| `"sunbeam/cache"` | `Cache`, `default` | `sunbeam_std_cache` (TTL-aware ETS cache with background sweeper) |
| `"sunbeam/application"` | `Application`, `default` | `sunbeam_std_app` (top-level OTP supervision tree + optional cluster) |

**GenServer ergonomic features**:
- `defineServer({ init, calls, casts, info?, continue?, codeChange?, terminate? })`: generates a typed server definition with `.startLink`, `.start`, `.childSpec`, `.connect(nameOrPid)`, and `.remote(name, node)` whose handles expose direct typed methods matching `calls` (`{ __sb_call, args }`) and `casts` (`{ __sb_cast, args }`).
- `GenServer.reply(reply, state)` / `GenServer.noreply(state)` / `GenServer.stopResult(reason, state, reply?)` return-value helpers (with `GenServer.reply(from, value)` disambiguated automatically when arg 1 is a `{ts_gs_from, _}` caller handle).
- Full OTP `handle_continue/2` (`{ ok: state, continue: arg }` → `handleContinue(arg, state)`), idle `timeout` (`timeout: ms` → delivers `"timeout"` to `handleInfo`), and `hibernate: true` support.

### 8.2 Cross-Node `disterl` Marshaling Invariant
- `GenServer` / `Cluster` / `Process` calls crossing distributed Erlang nodes (`{ name, node }` or `{ global }`) automatically marshal outgoing JS values via `sunbeam_otp:to_erlang/1` into pure, self-contained Erlang terms (no local ETS references!) and automatically unmarshal incoming Erlang terms via `sunbeam_otp:from_erlang/1` into JS values before invoking TypeScript callbacks.
- Server `state` stays local to the owning BEAM node, allowing arbitrary JS objects, Maps, arrays, or classes in state.

### 8.3 Zero-Downtime Hot Code Upgrades (`sunbeam reload` / `HotReload`)
1. `sunbeam_rt:reload_module(ModAtom)` clears the cached entry in `sunbeam_modules` for `ModAtom`, re-runs `ModAtom:'__sunbeam_init'()`, and returns the refreshed module exports object.
2. `sunbeam_std_hot_reload` coordinates live OTP upgrades via:
   `sys:suspend(Pid)` → `code:purge(Mod)` → `code:load_binary(Mod, File, BeamBin)` → `sunbeam_rt:reload_module(Mod)` → `sys:change_code(Pid, sunbeam_std_gen_server, OldVsn, Extra)` (invoking the upgraded handler's `codeChange(oldVsn, state, extra)` if defined) → `sys:resume(Pid)`.
3. Remote upgrades invoked by `sunbeam reload --node <target_node> --cookie <cookie>` execute `rpc:call(TargetNode, sunbeam_std_hot_reload, apply_remote_upgrade, [ModulesBinList])`.

### 8.4 Distributed Erlang CLI Flags (`sunbeam run` / `sunbeam bundle` / `sunbeam reload`)
`sunbeam run` (and generated release bundle launchers) accept the following distribution flags and forward them to `erl`:

| CLI Flag | Forwarded `erl` Argument |
|---|---|
| `--sname <short_name>` | `-sname <short_name>` |
| `--name <long_name>` | `-name <long_name>` |
| `--cookie <cookie>` | `-setcookie <cookie>` |
| `--erl-arg <arg>` (repeatable) | `<arg>` |
