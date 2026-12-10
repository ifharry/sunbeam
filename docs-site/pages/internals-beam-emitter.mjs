import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-beam-emitter",
  title: "Pure-Rust OTP 29 BEAM Bytecode Emitter",
  group: "Internals",
  description:
    "Inside crates/sunbeam-beam: IFF FOR1/BEAM container layout, OTP 29 chunks, compact term encoding, ETF + zlib literals, make_fun3 lambdas, exception instructions, and beam_validator invariants.",
  body: `
<p>
  <code>crates/sunbeam-beam</code> is a standalone Rust assembler that emits binary Erlang/OTP 29
  <code>.beam</code> files without invoking <code>erlc</code> or generating intermediate Erlang source.
  Because OTP's loader runs <code>beam_validator</code> and the BeamAsm JIT over every loaded module,
  the emitted bytecode must match OTP 29's exact binary format, chunk alignment, checksum, and
  abstract-machine invariants.
</p>

${h2("IFF FOR1/BEAM container and emitted chunks")}
<p>
  A <code>.beam</code> file is an Electronic Arts IFF container beginning with the 12-byte header
  <code>"FOR1"</code>, a big-endian 32-bit payload size (<code>chunks.len() + 4</code>), and the form
  type <code>"BEAM"</code>. Each chunk consists of a 4-byte ASCII tag, a 32-bit big-endian byte
  length, the payload bytes, and 0 to 3 zero padding bytes so the next chunk starts on a 4-byte
  boundary.
</p>

${codeBlock(
`0x00  "FOR1" | form_size:u32be | "BEAM"
      ├── AtU8   UTF-8 atom table (OTP 28/29 negative-count compact-length encoding)
      ├── Code   20-byte header + compact-encoded BEAM instruction stream + int_code_end
      ├── StrT   String pool (empty when JS strings live in LitT as binaries)
      ├── ImpT   Imported {ModAtom, FunAtom, Arity} table (12 bytes/entry)
      ├── ExpT   Exported {FunAtom, Arity, EntryLabel} table (12 bytes/entry)
      ├── FunT   Lambda table for make_fun3 (24 bytes/entry; omitted if 0 lambdas)
      ├── LitT   Constant pool in ETF v131, zlib-compressed (omitted if 0 literals)
      ├── LocT   Local {FunAtom, Arity, EntryLabel} table (12 bytes/entry)
      ├── Attr   ETF [{vsn, [Md5Int128]}] module version checksum
      ├── CInf   ETF [{version, "sunbeam-0.1.0"}, {options, []}, {source, "..."}]
      └── Line   Compressed source-location table mapping line/1 indices -> (file, line)`,
  "text"
)}

<p>
  <code>crates/sunbeam-beam/src/writer.rs</code> assembles these chunks in OTP's standard order and
  computes the 128-bit MD5 checksum over <code>AtU8</code>, <code>Code</code>, <code>StrT</code>,
  <code>ImpT</code>, <code>ExpT</code>, optional <code>FunT</code> (with <code>old_uniq</code> fields
  temporarily zeroed), and optional <code>LitT</code>:
</p>

${table(
  ["Chunk", "Binary Layout", "OTP 29 Details"],
  [
    [
      "<code>AtU8</code>",
      "<code>neg_count:i32be</code> followed by <code>(encode_u(len), utf8_bytes)*</code>",
      "Atom index 1 is always the module atom. Negative count selects OTP 28/29's compact-length format instead of the legacy 1-byte length prefix.",
    ],
    [
      "<code>Code</code>",
      "<code>sub_size(16) | format(0) | highest_opcode | label_count | func_count | bytecode...</code>",
      "<code>label_count = max_label + 1</code> (label 0 is reserved for <code>{f, 0}</code>). Ends with opcode 3 (<code>int_code_end</code>).",
    ],
    [
      "<code>StrT</code>",
      "Raw byte buffer",
      "Emitted as an empty chunk; UTF-8 JavaScript strings are stored as binaries in <code>LitT</code>.",
    ],
    [
      "<code>ImpT</code>",
      "<code>count:u32be</code> + <code>(mod_atom:u32, fun_atom:u32, arity:u32)*</code>",
      "0-based table referenced by <code>call_ext*</code>, <code>bif*</code>, and <code>gc_bif*</code>.",
    ],
    [
      "<code>ExpT</code> / <code>LocT</code>",
      "<code>count:u32be</code> + <code>(fun_atom:u32, arity:u32, entry_label:u32)*</code>",
      "Every function is registered upfront in <code>BeamModuleBuilder::build</code> before instruction encoding.",
    ],
    [
      "<code>FunT</code>",
      "<code>count:u32be</code> + 6 x <code>u32be</code> per lambda: <code>(fun_atom, total_arity, entry_label, index, num_free, old_uniq)</code>",
      "After computing module MD5, <code>old_uniq</code> is patched to the top 27 bits of MD5 (<code>top32 &gt;&gt; 5</code>).",
    ],
    [
      "<code>LitT</code>",
      "<code>uncompressed_len:u32be</code> + <code>zlib(count:u32be | (len:u32be | etf_bytes)*)</code>",
      "Literals are deduplicated by exact ETF bytes (keeping <code>+0.0</code> and <code>-0.0</code> distinct). Setting <code>compress_literals = false</code> emits a leading <code>0u32</code> and raw table bytes.",
    ],
    [
      "<code>Line</code>",
      "<code>version(0) | flags(0) | num_line_instrs | num_lines | num_fnames</code> + compact items + length-prefixed UTF-8 filenames",
      "Filename index 0 is the implicit <code>&lt;module&gt;.erl</code>; extra filenames are indexed <code>1..=N</code> and switched via <code>TAG_A</code> markers before <code>TAG_I</code> line numbers.",
    ],
  ]
)}

${h2("BEAM compact term encoding")}
<p>
  Every instruction operand in the <code>Code</code> chunk is encoded with OTP's variable-length
  compact term format (<code>crates/sunbeam-beam/src/compact.rs</code>). The low 3 bits of the lead
  byte carry the primary tag, and bits 3 and 4 select the width:
</p>

${table(
  ["Tag Constant", "3-Bit Value", "Meaning"],
  [
    ["<code>TAG_U</code>", "<code>0</code>", "Unsigned integer (arity, import index, lambda index, line index, word counts)"],
    ["<code>TAG_I</code>", "<code>1</code>", "Signed integer literal (inline small or multi-byte two's complement)"],
    ["<code>TAG_A</code>", "<code>2</code>", "1-based atom table index (<code>0</code> encodes empty list <code>[]</code> / <code>nil</code>)"],
    ["<code>TAG_X</code>", "<code>3</code>", "Argument / scratch register <code>x(N)</code>"],
    ["<code>TAG_Y</code>", "<code>4</code>", "Stack frame slot <code>y(N)</code>"],
    ["<code>TAG_F</code>", "<code>5</code>", "Label index (<code>0</code> means raise exception on failure)"],
    ["<code>TAG_Z</code>", "<code>7</code>", "Extended sub-tag: <code>1 = list</code>, <code>2 = float_reg</code>, <code>3 = alloc_list</code>, <code>4 = literal</code>"],
  ]
)}

<p>Value payloads use four width tiers identical to OTP 29's <code>beam_asm:encode/2</code>:</p>

${codeBlock(
`Tier 1 (0 <= n < 16):         1 byte   [ n:4 | 0:1 | tag:3 ]
Tier 2 (16 <= n < 2048):      2 bytes  [ n[10:8]:3 | 0:1 | 1:1 | tag:3 ] [ n[7:0]:8 ]
Tier 3 (2..=8 payload bytes): 1+k B    [ (k-2):3 | 1:1 | 1:1 | tag:3 ] [ big-endian two's complement bytes ]
Tier 4 (>= 9 payload bytes):  1+u+k B  [ 0b11111:5 | tag:3 ] [ encode_u(k-9) ] [ payload bytes ]`,
  "text"
)}

<p>
  Extended operands emit <code>TAG_Z</code> followed by a sub-tag and payload. For example, a literal
  pool reference is <code>{z, 4}, {u, lit_idx}</code>, an extended list (used by
  <code>init_yregs</code>, <code>put_tuple2</code>, <code>select_val</code>, and
  <code>make_fun3</code>) is <code>{z, 1}, {u, len}</code> followed by <code>len</code> encoded
  operands, and an allocation list (for <code>test_heap</code> before <code>make_fun3</code>) is
  <code>{z, 3}, {u, count}</code> followed by <code>(type, val)</code> pairs where
  <code>0 = words</code>, <code>1 = floats</code>, and <code>2 = funs</code>.
</p>

${h2("LitT External Term Format (ETF) encoding")}
<p>
  <code>crates/sunbeam-beam/src/etf.rs</code> serializes constant terms in ETF version <code>131</code>
  for <code>LitT</code>, <code>Attr</code>, and <code>CInf</code>:
</p>
<ul>
  <li><code>SMALL_ATOM_UTF8_EXT</code> (119) / <code>ATOM_UTF8_EXT</code> (118) for atoms.</li>
  <li><code>SMALL_INTEGER_EXT</code> (97), <code>INTEGER_EXT</code> (98), and <code>SMALL_BIG_EXT</code> (110) / <code>LARGE_BIG_EXT</code> (111) for integers and arbitrary-precision JS <code>BigInt</code> literals parsed directly from decimal, hex, octal, or binary source strings.</li>
  <li><code>NEW_FLOAT_EXT</code> (70) storing raw IEEE-754 big-endian 64-bit bit patterns so <code>-0.0</code> and <code>+0.0</code> remain distinct in the deduplication map.</li>
  <li><code>BINARY_EXT</code> (109) for UTF-8 JavaScript strings and raw <code>.json</code> module payloads.</li>
  <li><code>SMALL_TUPLE_EXT</code> (104), <code>LARGE_TUPLE_EXT</code> (105), <code>NIL_EXT</code> (106), <code>STRING_EXT</code> (107), <code>LIST_EXT</code> (108), and <code>MAP_EXT</code> (116) for structured literals such as <code>require_map</code> and <code>{ts_num, nan}</code>.</li>
</ul>

${h2("Closures (make_fun3) and exception instructions")}
<p>
  Every closure emitted by <code>sunbeam-codegen</code> uses OTP 29's <code>make_fun3</code> (opcode
  171) rather than legacy <code>make_fun2</code>. When <code>BeamDict::encode_instruction</code> sees
  <code>Instruction::MakeFun3 { entry_label, dst, env }</code>, it interns a <code>FunT</code> entry
  keyed by <code>entry_label</code>, resolves the local function's atom and total arity from
  <code>label_to_func</code>, and encodes <code>fun_idx</code>, <code>dst</code>, and
  <code>{list, env}</code>. The caller must precede <code>make_fun3</code> with a
  <code>test_heap</code> extended allocation list containing <code>{words, env.len()}</code> and
  <code>{funs, 1}</code> so the BEAM allocator reserves closure heap space upfront.
</p>
<p>
  JavaScript <code>try</code>/<code>catch</code>/<code>finally</code> compiles to native BEAM
  exception instructions:
</p>
<ul>
  <li><code>try</code> (104) stores a catch tag in a dedicated <code>y(N)</code> register and points its fail target at the handler label.</li>
  <li><code>try_end</code> (105) clears the catch tag on normal completion (followed by clearing <code>y(N)</code> to <code>[]</code>).</li>
  <li><code>try_case</code> (106) at the handler entry clears the catch tag and loads <code>x0 = Class</code>, <code>x1 = Reason</code>, and <code>x2 = RawCatchState</code>.</li>
  <li><code>build_stacktrace</code> (160) converts the raw catch state into a printable Erlang stacktrace list before calling <code>sunbeam_rt:catch_error/3</code>. <code>try_case_end</code> (107) and <code>raw_raise</code> (161) are also supported directly.</li>
</ul>

${h2("OTP 29 beam_validator invariants")}
<p>
  OTP 29's loader rejects any module that violates static safety checks in <code>beam_validator</code>.
  <code>sunbeam-beam</code> and <code>sunbeam-codegen</code> enforce six load-bearing invariants by
  construction:
</p>

${table(
  ["Invariant", "OTP 29 Requirement", "How sunbeam Enforces It"],
  [
    [
      "Minimum <code>highest_opcode</code>",
      "OTP 29 <code>beam_asm:reject_unsupported_versions/1</code> rejects modules whose <code>Code</code> header reports an old opcode ceiling.",
      "<code>BeamDict::new</code> initializes <code>highest_opcode = 181</code> (<code>update_record/5</code>) and raises it if any higher opcode (such as <code>bif3 = 185</code>) is emitted.",
    ],
    [
      "<code>func_info</code> guard ordering",
      "Jumping to <code>func_info_label</code> is only valid when no stack frame is currently allocated.",
      "<code>is_tuple</code> / <code>test_arity</code> guards on <code>x2</code> (<code>EnvTuple</code>) are emitted <em>before</em> <code>allocate</code>.",
    ],
    [
      "Complete Y-register initialization",
      "Every allocated <code>y(0..N-1)</code> slot must be initialized on all paths before any GC-capable call or <code>test_heap</code>.",
      "Prologue stores <code>x0</code>, <code>x1</code>, and unpacked captures, then emits <code>init_yregs</code> (172) for every remaining slot up to <code>total_y</code>.",
    ],
    [
      "<code>allocate</code> / <code>deallocate</code> symmetry",
      "Every <code>return</code> or <code>call*_last</code> must deallocate the exact frame size passed to <code>allocate</code>.",
      "Body emission writes <code>Deallocate(u32::MAX)</code> placeholders, patched in <code>FuncCompiler::finish</code> once <code>max_y_slots</code> is finalized.",
    ],
    [
      "Nested catch-tag ordering",
      "The BEAM stack scanner searches catch tags from lowest <code>y</code> index to highest; inner handlers must have strictly lower indices than outer handlers.",
      "<code>compute_fn_max_try_depth</code> reserves <code>max_try_depth</code> slots; <code>push_try_y</code> assigns from highest index down to lowest.",
    ],
    [
      "Live register &amp; heap bounds",
      "<code>test_heap</code>, <code>gc_bif*</code>, and <code>allocate</code> must specify accurate live <code>X</code> register counts and heap word budgets before <code>put_tuple2</code>, <code>put_list</code>, or <code>make_fun3</code>.",
      "Every tuple/list/closure emission is paired with an exact <code>test_heap</code> (or <code>AllocList</code> for funs), and <code>terminated</code> tracking suppresses unreachable dead instructions after jumps.",
    ],
  ]
)}

${admonition(
  "tip",
  "Inspecting emitted BEAM bytecode",
  `<p>Run <code>sb disasm path/to/module.beam</code> to disassemble any module emitted by <code>sunbeam-beam</code> through OTP's own <code>beam_disasm:file/1</code>.</p>`
)}
`,
};
