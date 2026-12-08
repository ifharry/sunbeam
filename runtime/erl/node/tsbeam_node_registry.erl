%%%-------------------------------------------------------------------
%%% @doc Central registry for all Node.js standard library modules and
%%% Web/Node globals for `tsbeam`.
%%% Implements the `docs/ABI.md` §7.3 contract:
%%%   - import_node/1
%%%   - install_globals/1
%%%   - builtin_modules/0
%%%   - is_builtin/1
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_node_registry).

-export([
    import_node/1,
    install_globals/1,
    builtin_modules/0,
    is_builtin/1
]).

-define(H, tsbeam_node_helpers).

%%====================================================================
%% Built-in Module List & Lookup
%%====================================================================

builtin_modules() ->
    [
        <<"_http_agent">>,
        <<"_http_client">>,
        <<"_http_common">>,
        <<"_http_incoming">>,
        <<"_http_outgoing">>,
        <<"_http_server">>,
        <<"assert">>,
        <<"assert/strict">>,
        <<"async_hooks">>,
        <<"buffer">>,
        <<"child_process">>,
        <<"cluster">>,
        <<"console">>,
        <<"constants">>,
        <<"crypto">>,
        <<"dgram">>,
        <<"diagnostics_channel">>,
        <<"dns">>,
        <<"dns/promises">>,
        <<"domain">>,
        <<"events">>,
        <<"fs">>,
        <<"fs/promises">>,
        <<"http">>,
        <<"http2">>,
        <<"https">>,
        <<"inspector">>,
        <<"inspector/promises">>,
        <<"module">>,
        <<"net">>,
        <<"os">>,
        <<"path">>,
        <<"path/posix">>,
        <<"path/win32">>,
        <<"perf_hooks">>,
        <<"process">>,
        <<"punycode">>,
        <<"querystring">>,
        <<"readline">>,
        <<"readline/promises">>,
        <<"repl">>,
        <<"sea">>,
        <<"sqlite">>,
        <<"stream">>,
        <<"stream/consumers">>,
        <<"stream/promises">>,
        <<"stream/web">>,
        <<"string_decoder">>,
        <<"sys">>,
        <<"test">>,
        <<"test/reporters">>,
        <<"timers">>,
        <<"timers/promises">>,
        <<"tls">>,
        <<"trace_events">>,
        <<"tty">>,
        <<"url">>,
        <<"util">>,
        <<"util/types">>,
        <<"v8">>,
        <<"vm">>,
        <<"wasi">>,
        <<"worker_threads">>,
        <<"zlib">>
    ].

strip_node_prefix(<<"node:", Rest/binary>>) -> Rest;
strip_node_prefix(Other) when is_binary(Other) -> Other;
strip_node_prefix(Other) -> strip_node_prefix(?H:to_bin(Other)).

is_builtin(SpecBin) ->
    Norm = strip_node_prefix(SpecBin),
    lists:member(Norm, builtin_modules()).

%%====================================================================
%% Module Loader (Memoized per specifier)
%%====================================================================

import_node(SpecBin) ->
    Norm = strip_node_prefix(SpecBin),
    CacheKey = {node_mod_cache, Norm},
    case ?H:pt_get(CacheKey) of
        undefined ->
            ?H:ensure_table(),
            Mod = load_module(Norm),
            ?H:pt_put(CacheKey, Mod),
            Mod;
        Cached ->
            Cached
    end.

load_module(<<"fs">>) -> tsbeam_node_fs:exports();
load_module(<<"fs/promises">>) -> tsbeam_node_fs:promises_exports();
load_module(<<"path">>) -> tsbeam_node_path:exports();
load_module(<<"path/posix">>) -> tsbeam_node_path:posix_exports();
load_module(<<"path/win32">>) -> tsbeam_node_path:win32_exports();
load_module(<<"os">>) -> tsbeam_node_os:exports();
load_module(<<"process">>) -> tsbeam_node_process:exports();
load_module(<<"buffer">>) -> tsbeam_node_buffer:exports();
load_module(<<"events">>) -> tsbeam_node_events:exports();
load_module(<<"stream">>) -> tsbeam_node_stream:exports();
load_module(<<"stream/promises">>) -> tsbeam_node_stream:promises_exports();
load_module(<<"stream/web">>) -> tsbeam_node_stream:web_exports();
load_module(<<"stream/consumers">>) -> tsbeam_node_stream:consumers_exports();
load_module(<<"util">>) -> tsbeam_node_util:exports();
load_module(<<"util/types">>) -> tsbeam_node_util:types_exports();
load_module(<<"url">>) -> tsbeam_node_url:exports();
load_module(<<"querystring">>) -> tsbeam_node_querystring:exports();
load_module(<<"assert">>) -> tsbeam_node_assert:exports();
load_module(<<"assert/strict">>) -> tsbeam_node_assert:strict_exports();
load_module(<<"console">>) -> tsbeam_node_console:exports();
load_module(<<"timers">>) -> tsbeam_node_timers:exports();
load_module(<<"timers/promises">>) -> tsbeam_node_timers:promises_exports();
load_module(<<"crypto">>) -> tsbeam_node_crypto:exports();
load_module(<<"zlib">>) -> tsbeam_node_zlib:exports();
load_module(<<"net">>) -> tsbeam_node_net:net_exports();
load_module(<<"dgram">>) -> tsbeam_node_net:dgram_exports();
load_module(<<"dns">>) -> tsbeam_node_net:dns_exports();
load_module(<<"dns/promises">>) -> tsbeam_node_net:dns_promises_exports();
load_module(<<"tls">>) -> tsbeam_node_net:tls_exports();
load_module(<<"http">>) -> tsbeam_node_http:http_exports();
load_module(<<"https">>) -> tsbeam_node_http:https_exports();
load_module(<<"http2">>) -> tsbeam_node_http:http2_exports();
load_module(<<"_http_agent">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_client">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_common">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_incoming">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_outgoing">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_server">>) -> tsbeam_node_runtime_mods:http_common_exports();
load_module(<<"child_process">>) -> tsbeam_node_child_process:exports();
load_module(<<"worker_threads">>) -> tsbeam_node_concurrency:worker_threads_exports();
load_module(<<"cluster">>) -> tsbeam_node_concurrency:cluster_exports();
load_module(<<"async_hooks">>) -> tsbeam_node_concurrency:async_hooks_exports();
load_module(<<"perf_hooks">>) -> tsbeam_node_concurrency:perf_hooks_exports();
load_module(<<"diagnostics_channel">>) -> tsbeam_node_concurrency:diagnostics_channel_exports();
load_module(<<"string_decoder">>) -> tsbeam_node_runtime_mods:string_decoder_exports();
load_module(<<"readline">>) -> tsbeam_node_runtime_mods:readline_exports();
load_module(<<"readline/promises">>) -> tsbeam_node_runtime_mods:readline_promises_exports();
load_module(<<"tty">>) -> tsbeam_node_runtime_mods:tty_exports();
load_module(<<"vm">>) -> tsbeam_node_runtime_mods:vm_exports();
load_module(<<"module">>) -> tsbeam_node_runtime_mods:module_exports();
load_module(<<"v8">>) -> tsbeam_node_runtime_mods:v8_exports();
load_module(<<"test">>) -> tsbeam_node_runtime_mods:test_exports();
load_module(<<"test/reporters">>) -> tsbeam_node_runtime_mods:test_reporters_exports();
load_module(<<"punycode">>) -> tsbeam_node_runtime_mods:punycode_exports();
load_module(<<"constants">>) -> tsbeam_node_runtime_mods:constants_exports();
load_module(<<"domain">>) -> tsbeam_node_runtime_mods:domain_exports();
load_module(<<"inspector">>) -> tsbeam_node_runtime_mods:inspector_exports();
load_module(<<"inspector/promises">>) -> tsbeam_node_runtime_mods:inspector_exports();
load_module(<<"sys">>) -> tsbeam_node_runtime_mods:sys_exports();
load_module(<<"trace_events">>) -> tsbeam_node_runtime_mods:trace_events_exports();
load_module(<<"repl">>) -> tsbeam_node_runtime_mods:repl_exports();
load_module(<<"wasi">>) -> tsbeam_node_runtime_mods:wasi_exports();
load_module(<<"sqlite">>) -> tsbeam_node_runtime_mods:sqlite_exports();
load_module(<<"sea">>) -> tsbeam_node_runtime_mods:sea_exports();
load_module(Unknown) ->
    Err = ?H:make_error(<<"Error">>, <<"Cannot find built-in module 'node:", Unknown/binary, "'">>),
    ?H:set(Err, <<"code">>, <<"ERR_UNKNOWN_BUILTIN_MODULE">>),
    tsbeam_rt:throw_js(Err).

%%====================================================================
%% Global Installation (Web & Node.js Globals)
%%====================================================================

install_globals(GlobalObj) ->
    ?H:ensure_table(),
    case ?H:state_get(installed_global_obj) of
        GlobalObj ->
            ok;
        _ ->
            try ets:delete_all_objects(tsbeam_node_state) catch _:_ -> ok end,
            ?H:pt_clear_all(),
            ?H:state_put(installed_global_obj, GlobalObj)
    end,
    %% Core Node globals (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"process">>, false, fun() -> tsbeam_node_process:process_object() end),
    safe_set_global(GlobalObj, <<"Buffer">>, false, fun() -> tsbeam_node_buffer:buffer_ctor() end),
    safe_set_global(GlobalObj, <<"console">>, false, fun() -> tsbeam_node_console:console_object() end),
    safe_set_global(GlobalObj, <<"DOMException">>, false, fun() -> tsbeam_node_buffer:dom_exception_ctor() end),
    safe_set_global(GlobalObj, <<"atob">>, true, fun() -> tsbeam_node_buffer:atob_fn() end),
    safe_set_global(GlobalObj, <<"btoa">>, true, fun() -> tsbeam_node_buffer:btoa_fn() end),

    %% Timers (enumerable in Node v24)
    safe_set_global(GlobalObj, <<"setTimeout">>, true, fun() -> tsbeam_node_timers:set_timeout_fn() end),
    safe_set_global(GlobalObj, <<"clearTimeout">>, true, fun() -> tsbeam_node_timers:clear_timeout_fn() end),
    safe_set_global(GlobalObj, <<"setInterval">>, true, fun() -> tsbeam_node_timers:set_interval_fn() end),
    safe_set_global(GlobalObj, <<"clearInterval">>, true, fun() -> tsbeam_node_timers:clear_interval_fn() end),
    safe_set_global(GlobalObj, <<"setImmediate">>, true, fun() -> tsbeam_node_timers:set_immediate_fn() end),
    safe_set_global(GlobalObj, <<"clearImmediate">>, true, fun() -> tsbeam_node_timers:clear_immediate_fn() end),

    %% URL & Encoding (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"URL">>, false, fun() -> tsbeam_node_url:url_ctor() end),
    safe_set_global(GlobalObj, <<"URLSearchParams">>, false, fun() -> tsbeam_node_url:url_search_params_ctor() end),
    safe_set_global(GlobalObj, <<"TextEncoder">>, false, fun() -> tsbeam_node_util:text_encoder_ctor() end),
    safe_set_global(GlobalObj, <<"TextDecoder">>, false, fun() -> tsbeam_node_util:text_decoder_ctor() end),

    %% Events & Abort (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Event">>, false, fun() -> tsbeam_node_events:event_ctor() end),
    safe_set_global(GlobalObj, <<"CustomEvent">>, false, fun() -> tsbeam_node_events:custom_event_ctor() end),
    safe_set_global(GlobalObj, <<"EventTarget">>, false, fun() -> tsbeam_node_events:event_target_ctor() end),
    safe_set_global(GlobalObj, <<"AbortController">>, false, fun() -> tsbeam_node_events:abort_controller_ctor() end),
    safe_set_global(GlobalObj, <<"AbortSignal">>, false, fun() -> tsbeam_node_events:abort_signal_ctor() end),

    %% Fetch / HTTP Web APIs (fetch is enumerable; classes non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Headers">>, false, fun() -> tsbeam_node_http:headers_ctor() end),
    safe_set_global(GlobalObj, <<"Request">>, false, fun() -> tsbeam_node_http:request_ctor() end),
    safe_set_global(GlobalObj, <<"Response">>, false, fun() -> tsbeam_node_http:response_ctor() end),
    safe_set_global(GlobalObj, <<"FormData">>, false, fun() -> tsbeam_node_http:form_data_ctor() end),
    safe_set_global(GlobalObj, <<"fetch">>, true, fun() -> tsbeam_node_http:fetch_fn() end),

    %% Blob / File (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Blob">>, false, fun() -> tsbeam_node_buffer:blob_ctor() end),
    safe_set_global(GlobalObj, <<"File">>, false, fun() -> tsbeam_node_buffer:file_ctor() end),

    %% Web Streams (all 17 classes, exact same references as require('stream/web'), non-enumerable in Node v24)
    WebStreams = try tsbeam_node_stream:web_exports() catch _:_ -> undefined end,
    WebStreamNames = [
        <<"ReadableStream">>,
        <<"ReadableStreamDefaultReader">>,
        <<"ReadableStreamBYOBReader">>,
        <<"ReadableStreamBYOBRequest">>,
        <<"ReadableByteStreamController">>,
        <<"ReadableStreamDefaultController">>,
        <<"TransformStream">>,
        <<"TransformStreamDefaultController">>,
        <<"WritableStream">>,
        <<"WritableStreamDefaultWriter">>,
        <<"WritableStreamDefaultController">>,
        <<"ByteLengthQueuingStrategy">>,
        <<"CountQueuingStrategy">>,
        <<"TextEncoderStream">>,
        <<"TextDecoderStream">>,
        <<"CompressionStream">>,
        <<"DecompressionStream">>
    ],
    case WebStreams of
        undefined -> ok;
        _ ->
            lists:foreach(fun(Name) ->
                safe_set_global(GlobalObj, Name, false, fun() -> ?H:get(WebStreams, Name) end)
            end, WebStreamNames)
    end,

    %% Crypto, Performance (enumerable), Messaging (non-enumerable)
    safe_set_global(GlobalObj, <<"crypto">>, true, fun() -> tsbeam_node_crypto:webcrypto_object() end),
    safe_set_global(GlobalObj, <<"performance">>, true, fun() -> tsbeam_node_concurrency:performance_object() end),
    safe_set_global(GlobalObj, <<"MessageChannel">>, false, fun() -> tsbeam_node_concurrency:message_channel_ctor() end),
    safe_set_global(GlobalObj, <<"MessagePort">>, false, fun() -> tsbeam_node_concurrency:message_port_ctor() end),
    ok.

safe_set_global(GlobalObj, NameBin, Enumerable, ValThunk) ->
    try
        Val = ValThunk(),
        tsbeam_js:define_property(GlobalObj, NameBin, #{
            value => Val,
            writable => true,
            enumerable => Enumerable,
            configurable => true
        })
    catch
        _:_ -> ok
    end.
