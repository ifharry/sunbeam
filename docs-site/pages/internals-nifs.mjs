import { codeBlock, admonition, h2, h3, table } from "../lib/render.mjs";

export default {
  slug: "internals-nifs",
  title: "Native C and SIMD NIF Layer",
  group: "Internals",
  description:
    "Inside runtime/nif: build flags, dynamic dirty-CPU and dirty-IO scheduler thresholds, mutbuf with AVX2 SIMD, OpenSSL 3.5.5 crypto and TLS 1.3 memory-BIOs, libdeflate/zlib, libsqlite3, POSIX fs, HTTP wire building, and pure-Erlang fallback.",
  body: `
<p>
  <code>runtime/nif/sunbeam_nif.c</code> and its Erlang wrapper <code>runtime/nif/sunbeam_nif.erl</code>
  provide an optional C11/SIMD NIF shared library (<code>sunbeam_nif.so</code>) that accelerates
  byte buffers, cryptography, TLS 1.3, compression, SQLite, direct POSIX filesystem calls, URL and
  query parsing, HTTP/1.1 framing, and WebSocket masking. Every NIF is thread-safe with zero global
  mutable state (reusable contexts live in <code>pthread_key_t</code> thread-local storage), and
  every caller falls back cleanly to pure Erlang when <code>sunbeam_nif:is_loaded/0</code> returns
  <code>false</code>.
</p>

${h2("Compilation flags and incremental build")}
<p>
  <code>runtime/nif/build_nif.sh</code> compiles <code>sunbeam_nif.c</code> into a temporary file
  and atomically renames it to <code>sunbeam_nif.so</code> so concurrent readers never observe a
  partially linked shared object:
</p>

${codeBlock(
`"$CC_BIN" -O3 -march=native -flto=auto -shared -fPIC \\
    -Wall -Wextra -Werror \\
    -I"$ERL_INCLUDE_DIR" $EXTRA_CFLAGS \\
    "$SRC_C" -o "$TMP_SO" $EXTRA_LIBS
mv -f "$TMP_SO" "$OUT_SO"`,
  "bash"
)}

<ul>
  <li><code>-O3 -march=native -flto=auto</code> enables host-specific SIMD instruction sets (including AVX2 on x86-64) and link-time optimization across the compilation unit.</li>
  <li><code>-lssl -lcrypto -lz</code> (resolved via <code>pkg-config openssl zlib</code> when available) link OpenSSL and zlib directly; optional accelerators <code>libdeflate.so.0</code> and <code>libsqlite3.so.0</code> are loaded dynamically at runtime via <code>dlopen</code> so machines without those packages still build and load <code>sunbeam_nif.so</code>.</li>
  <li><code>crates/sunbeam-cli/src/erl.rs</code> copies a pre-built <code>sunbeam_nif.so</code> into the writable runtime cache directory when fresh, or invokes <code>build_nif.sh &lt;out_rt_dir&gt;</code> without ever writing into a read-only installation prefix.</li>
</ul>

${h2("Dynamic dirty-CPU and dirty-IO threshold dispatch")}
<p>
  Marking a NIF statically as dirty forces a scheduler migration even for tiny inputs, while running
  large I/O or cryptographic workloads on a normal BEAM scheduler starves other processes. All
  entries in <code>nif_funcs[]</code> are registered with flag <code>0</code> (normal scheduler) and
  dynamically re-schedule themselves onto OTP's dirty pools via <code>enif_schedule_nif/5</code> only
  when input sizes exceed empirically chosen thresholds:
</p>

${table(
  ["Workload", "Threshold Macro", "Dirty Pool", "Behavior Below Threshold"],
  [
    [
      "<code>fs_read_file</code>",
      "<code>FS_DIRTY_READ_THRESHOLD</code> (256 KiB) or non-regular file",
      "<code>ERL_NIF_DIRTY_JOB_IO_BOUND</code>",
      "Inline <code>open</code> / <code>fstat</code> / <code>read</code> on normal scheduler.",
    ],
    [
      "<code>fs_write_file</code>, <code>fs_append_file</code>",
      "<code>FS_DIRTY_WRITE_THRESHOLD</code> (64 KiB)",
      "<code>ERL_NIF_DIRTY_JOB_IO_BOUND</code>",
      "Inline POSIX write loop with <code>EINTR</code> retry.",
    ],
    [
      "SHA-256, general hash, HMAC, AES-GCM (binary &amp; <code>mutbuf</code>)",
      "<code>CRYPTO_DIRTY_BYTES</code> (64 KiB)",
      "<code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code>",
      "Inline OpenSSL EVP call; accounts reductions via <code>enif_consume_timeslice</code> for inputs &gt;= 8 KiB.",
    ],
    [
      "<code>crypto_pbkdf2</code>",
      "<code>PBKDF2_DIRTY_ITERS</code> (1,000 iterations)",
      "<code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code>",
      "Inline <code>PKCS5_PBKDF2_HMAC</code>.",
    ],
    [
      "<code>zlib_gzip</code>, <code>gunzip</code>, <code>deflate</code>, <code>inflate</code>, <code>unzip</code>",
      "<code>ZLIB_DIRTY_BYTES</code> (32 KiB)",
      "<code>ERL_NIF_DIRTY_JOB_CPU_BOUND</code>",
      "Inline thread-local <code>libdeflate</code> or <code>z_stream</code> execution.",
    ],
  ]
)}

${h2("Mutable native byte buffer (mutbuf) and AVX2 SIMD")}
<p>
  Erlang binaries are immutable, so mutating a single byte of a Node.js <code>Buffer</code> or
  <code>TypedArray</code> in pure Erlang would allocate a full copy of the buffer.
  <code>sunbeam_nif.c</code> introduces a reference-counted NIF resource type
  (<code>g_mutbuf_rt</code>, <code>MutBufRes { unsigned char *data; size_t len; }</code>) that backs
  <code>Buffer</code>, <code>ArrayBuffer</code>, and <code>TypedArray</code> views with O(1) in-place
  reads and writes and zero-copy subarray slicing:
</p>
<ul>
  <li>
    <strong>Typed scalar accessors</strong>: <code>mutbuf_get_u8</code>/<code>set_u8</code>,
    <code>read/write_u16_{be,le}</code>, <code>read/write_{u32,i32,f64}_{be,le}</code>, plus
    <code>mutbuf_copy</code>, <code>mutbuf_write_bytes</code>, <code>mutbuf_equals</code>, and
    <code>mutbuf_compare</code>.
  </li>
  <li>
    <strong>AVX2 <code>vpshufb</code> hex encoding</strong>: both <code>buf_hex_encode</code> and
    <code>mutbuf_hex_encode</code> split 16 input bytes into high/low nibbles, interleave them with
    <code>_mm_unpacklo_epi8</code> / <code>_mm_unpackhi_epi8</code>, and translate 32 ASCII hex bytes
    per iteration using <code>_mm256_shuffle_epi8</code> (<code>vpshufb</code>) against a broadcast
    <code>"0123456789abcdef"</code> LUT, falling back to 2-byte LUT table copies for tails.
  </li>
  <li>
    <strong>Base64, byte-swapping, fill, search, and WebSocket unmasking</strong>:
    <code>buf_b64_encode</code>/<code>decode</code> and <code>mutbuf_b64_encode</code> support both
    standard and URL-safe alphabets; <code>mutbuf_swap{16,32,64}</code> and <code>mutbuf_fill</code>
    mutate slices in place; <code>mutbuf_index_of</code> dispatches to <code>memchr</code> (1-byte
    needle) or glibc <code>memmem</code>; and <code>ws_unmask</code> / <code>ws_unmask_mutbuf</code>
    apply RFC 6455 4-byte XOR masks with AVX2 vectors.
  </li>
</ul>

${h2("OpenSSL 3.5.5 crypto and TLS 1.3 memory-BIOs")}
<p>
  All cryptographic operations call OpenSSL 3.5.5 EVP interfaces directly and reuse per-thread
  <code>EVP_CIPHER_CTX</code> handles cached inside <code>TlsCache</code> (keyed by
  <code>g_tls_key</code>) to avoid repeated context allocations:
</p>
<ul>
  <li>
    <strong>Fused one-shot hashing and <code>mutbuf</code> crypto</strong>:
    <code>crypto_sha256_hex/1</code>, <code>crypto_hash_hex/2</code>, and
    <code>crypto_hmac_hex/3</code> run <code>EVP_Digest</code> / <code>HMAC</code> and AVX2
    <code>hex_encode_bytes</code> in a single NIF call without allocating an intermediate raw digest
    binary. Matching <code>*_mutbuf</code> and <code>*_mutbuf_hex</code> variants (including
    <code>crypto_aes_gcm_enc_mutbuf/7</code> and <code>crypto_aes_gcm_dec_mutbuf/8</code>) read
    directly from <code>r-&gt;data + off</code> with zero binary copy.
  </li>
  <li>
    <strong>OpenSSL TLS 1.3 memory-BIOs</strong>: <code>tls_ctx_new/2</code>,
    <code>tls_client_ctx_new/0</code>, <code>tls_new/1</code>, <code>tls_new_client/1</code>,
    <code>tls_feed_and_read/2</code>, <code>tls_write/2</code>, <code>tls_shutdown/1</code>, and
    <code>tls_version/1</code> wrap <code>SSL_CTX</code> (<code>g_tls_ctx_rt</code>) and
    <code>SSL</code> + paired memory <code>BIO</code>s (<code>rbio</code> / <code>wbio</code>,
    <code>g_tls_ssl_rt</code>, protected by a per-session <code>pthread_mutex_t</code>). Server
    contexts configure <code>TLS1_2_VERSION..TLS1_3_VERSION</code>, parse PEM certificate chains and
    private keys from in-memory <code>BIO_new_mem_buf</code>, and enable
    <code>SSL_OP_NO_COMPRESSION</code>, <code>SSL_SESS_CACHE_SERVER</code>, and
    <code>SSL_MODE_RELEASE_BUFFERS</code>. Because all socket I/O stays in Erlang's
    <code>gen_tcp</code> while encryption/decryption runs inside memory BIOs, TLS connections scale
    across all BEAM schedulers without per-connection Erlang <code>ssl</code> state-machine overhead.
  </li>
</ul>

${h2("Compression (libdeflate + zlib) and SQLite3")}
<p>
  Two external C libraries are loaded lazily via <code>dlopen</code> inside <code>nif_load</code>:
</p>
<ul>
  <li>
    <strong><code>libdeflate</code> with <code>libz</code> fallback</strong>:
    <code>init_libdeflate_dl()</code> opens <code>libdeflate.so.0</code> (or
    <code>libdeflate.so</code>) and caches per-thread <code>libdeflate_compressor</code> and
    <code>libdeflate_decompressor</code> instances inside <code>TlsCache</code>. Single-member gzip,
    zlib, and raw deflate payloads execute on <code>libdeflate</code>'s SIMD encoder/decoder and
    fall back transparently to thread-local <code>z_stream</code> handles when
    <code>libdeflate</code> is absent or encounters multi-member gzip streams.
  </li>
  <li>
    <strong><code>libsqlite3</code> prepared statement caching</strong>:
    <code>init_sqlite3_dl()</code> loads <code>libsqlite3.so.0</code> and exposes two NIF resource
    types: <code>SqliteDbRes</code> (opened with <code>SQLITE_OPEN_NOMUTEX</code> because
    <code>SqliteDbRes.mu</code> serializes access without double-locking) and
    <code>SqliteStmtRes</code> (holding a compiled <code>sqlite3_stmt *</code>,
    <code>needs_clear</code> reset flag, parameter count, and pre-cached column name strings and
    lengths populated once by <code>sqlite_stmt_cache_cols</code>). Batch execution
    (<code>sqlite_exec_batch/2</code>) and row extraction (<code>sqlite_get_map</code>,
    <code>sqlite_all_maps</code>, <code>sqlite_get_vals</code>, <code>sqlite_all_vals</code>) reuse
    the prepared statement across calls and finalize safely in <code>sqlite_stmt_dtor</code>.
  </li>
</ul>

${h2("Direct POSIX fs and zero-copy HTTP/1.1 wire builder")}
<p>
  Standard Erlang <code>file:read_file/1</code> and <code>file:read_file_info/1</code> route requests
  through the single registered <code>file_server_2</code> process, which becomes a serialization
  bottleneck under concurrent multi-core workloads. <code>sunbeam_nif</code>'s direct filesystem NIFs
  (<code>fs_read_file</code>, <code>fs_write_file</code>, <code>fs_append_file</code>,
  <code>fs_stat</code>, <code>fs_lstat</code>, <code>fs_stat_full</code>, <code>fs_lstat_full</code>,
  <code>fs_exists</code>, <code>fs_readdir</code>) invoke POSIX <code>open(O_CLOEXEC)</code>,
  <code>fstat</code>, <code>read</code>, <code>write</code>, <code>stat</code>/<code>lstat</code>,
  and <code>opendir</code>/<code>readdir</code> directly on the calling scheduler (or dirty I/O
  scheduler above threshold), bypassing <code>file_server_2</code> entirely.
</p>
<p>
  For HTTP/1.1 servers, <code>http_parse_request/1</code>, <code>http_parse_response/1</code>, and
  <code>http_build_response/4</code> eliminate Erlang iolist construction and repeated binary
  concatenation. <code>nif_http_build_response(StatusCode, StatusMsg, HeadersList, BodyBin)</code>
  performs a two-pass assembly:
</p>

${codeBlock(
`Pass 1: walk StatusCode, StatusMsg, HeadersList, and BodyBin
        -> detect Content-Length / Transfer-Encoding (ASCII case-insensitive)
        -> skip body & Content-Length for 1xx / 204 / 304 responses
        -> compute exact total byte count
Pass 2: single enif_make_new_binary(env, total, &res)
        -> linear memcpy of status line, headers, auto Content-Length, CRLF, and body`,
  "text"
)}

${h2("Pure-Erlang fallback guarantees (is_loaded/0)")}
<p>
  <code>sunbeam_nif.erl</code> registers <code>-on_load(init/0)</code>, which searches for
  <code>sunbeam_nif.so</code> in <code>SUNBEAM_NIF_PATH</code>, alongside <code>sunbeam_nif.beam</code>,
  in <code>../nif/</code>, in <code>code:priv_dir(sunbeam)</code>, and in
  <code>runtime/nif/sunbeam_nif</code>. Critically, <code>init/0</code> <em>always returns
  <code>ok</code></em> even if no shared library is found. When loaded, the C function
  <code>nif_is_loaded</code> atomically replaces the Erlang stub <code>is_loaded() -&gt; false</code>
  with <code>true</code>. Every module in <code>runtime/erl/node/</code> guards NIF calls behind
  <code>sunbeam_nif:is_loaded()</code> (and <code>sunbeam_nif:sqlite_available()</code> for SQLite),
  guaranteeing that <code>sunbeam</code> remains functional on environments without a C compiler.
</p>

${admonition(
  "note",
  "Inspecting NIF availability at runtime",
  `<p>You can verify whether the native library is active from any Erlang shell or <code>otp:sunbeam_nif</code> import by checking <code>sunbeam_nif:is_loaded()</code> and <code>sunbeam_nif:sqlite_available()</code>. Set <code>SUNBEAM_DEBUG_NIF=1</code> during <code>sb run</code> to print compiler diagnostics if an automatic NIF build is skipped.</p>`
)}
`,
};
