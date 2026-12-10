%%%-------------------------------------------------------------------
%%% @doc Central registry for all Node.js standard library modules and
%%% Web/Node globals for `sunbeam`.
%%% Implements the `docs/ABI.md` §7.3 contract:
%%%   - import_node/1
%%%   - install_globals/1
%%%   - builtin_modules/0
%%%   - is_builtin/1
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_registry).

-export([
    import_node/1,
    install_globals/1,
    builtin_modules/0,
    is_builtin/1
]).

-define(H, sunbeam_node_helpers).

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

load_module(<<"fs">>) -> sunbeam_node_fs:exports();
load_module(<<"fs/promises">>) -> sunbeam_node_fs:promises_exports();
load_module(<<"path">>) -> sunbeam_node_path:exports();
load_module(<<"path/posix">>) -> sunbeam_node_path:posix_exports();
load_module(<<"path/win32">>) -> sunbeam_node_path:win32_exports();
load_module(<<"os">>) -> sunbeam_node_os:exports();
load_module(<<"process">>) -> sunbeam_node_process:exports();
load_module(<<"buffer">>) -> sunbeam_node_buffer:exports();
load_module(<<"events">>) -> sunbeam_node_events:exports();
load_module(<<"stream">>) -> sunbeam_node_stream:exports();
load_module(<<"stream/promises">>) -> sunbeam_node_stream:promises_exports();
load_module(<<"stream/web">>) -> sunbeam_node_stream:web_exports();
load_module(<<"stream/consumers">>) -> sunbeam_node_stream:consumers_exports();
load_module(<<"util">>) -> sunbeam_node_util:exports();
load_module(<<"util/types">>) -> sunbeam_node_util:types_exports();
load_module(<<"url">>) -> sunbeam_node_url:exports();
load_module(<<"querystring">>) -> sunbeam_node_querystring:exports();
load_module(<<"assert">>) -> sunbeam_node_assert:exports();
load_module(<<"assert/strict">>) -> sunbeam_node_assert:strict_exports();
load_module(<<"console">>) -> sunbeam_node_console:exports();
load_module(<<"timers">>) -> sunbeam_node_timers:exports();
load_module(<<"timers/promises">>) -> sunbeam_node_timers:promises_exports();
load_module(<<"crypto">>) -> sunbeam_node_crypto:exports();
load_module(<<"zlib">>) -> sunbeam_node_zlib:exports();
load_module(<<"net">>) -> sunbeam_node_net:net_exports();
load_module(<<"dgram">>) -> sunbeam_node_net:dgram_exports();
load_module(<<"dns">>) -> sunbeam_node_net:dns_exports();
load_module(<<"dns/promises">>) -> sunbeam_node_net:dns_promises_exports();
load_module(<<"tls">>) -> sunbeam_node_net:tls_exports();
load_module(<<"http">>) -> sunbeam_node_http:http_exports();
load_module(<<"https">>) -> sunbeam_node_http:https_exports();
load_module(<<"http2">>) -> sunbeam_node_http:http2_exports();
load_module(<<"_http_agent">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_client">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_common">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_incoming">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_outgoing">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"_http_server">>) -> sunbeam_node_runtime_mods:http_common_exports();
load_module(<<"child_process">>) -> sunbeam_node_child_process:exports();
load_module(<<"worker_threads">>) -> sunbeam_node_concurrency:worker_threads_exports();
load_module(<<"cluster">>) -> sunbeam_node_concurrency:cluster_exports();
load_module(<<"async_hooks">>) -> sunbeam_node_concurrency:async_hooks_exports();
load_module(<<"perf_hooks">>) -> sunbeam_node_concurrency:perf_hooks_exports();
load_module(<<"diagnostics_channel">>) -> sunbeam_node_concurrency:diagnostics_channel_exports();
load_module(<<"string_decoder">>) -> sunbeam_node_runtime_mods:string_decoder_exports();
load_module(<<"readline">>) -> sunbeam_node_runtime_mods:readline_exports();
load_module(<<"readline/promises">>) -> sunbeam_node_runtime_mods:readline_promises_exports();
load_module(<<"tty">>) -> sunbeam_node_runtime_mods:tty_exports();
load_module(<<"vm">>) -> sunbeam_node_runtime_mods:vm_exports();
load_module(<<"module">>) -> sunbeam_node_runtime_mods:module_exports();
load_module(<<"v8">>) -> sunbeam_node_runtime_mods:v8_exports();
load_module(<<"test">>) -> sunbeam_node_runtime_mods:test_exports();
load_module(<<"test/reporters">>) -> sunbeam_node_runtime_mods:test_reporters_exports();
load_module(<<"punycode">>) -> sunbeam_node_runtime_mods:punycode_exports();
load_module(<<"constants">>) -> sunbeam_node_runtime_mods:constants_exports();
load_module(<<"domain">>) -> sunbeam_node_runtime_mods:domain_exports();
load_module(<<"inspector">>) -> sunbeam_node_runtime_mods:inspector_exports();
load_module(<<"inspector/promises">>) -> sunbeam_node_runtime_mods:inspector_exports();
load_module(<<"sys">>) -> sunbeam_node_runtime_mods:sys_exports();
load_module(<<"trace_events">>) -> sunbeam_node_runtime_mods:trace_events_exports();
load_module(<<"repl">>) -> sunbeam_node_runtime_mods:repl_exports();
load_module(<<"wasi">>) -> sunbeam_node_runtime_mods:wasi_exports();
load_module(<<"sqlite">>) -> sunbeam_node_runtime_mods:sqlite_exports();
load_module(<<"sea">>) -> sunbeam_node_runtime_mods:sea_exports();
load_module(Unknown) ->
    Err = ?H:make_error(<<"Error">>, <<"Cannot find built-in module 'node:", Unknown/binary, "'">>),
    ?H:set(Err, <<"code">>, <<"ERR_UNKNOWN_BUILTIN_MODULE">>),
    sunbeam_rt:throw_js(Err).

%%====================================================================
%% Global Installation (Web & Node.js Globals)
%%====================================================================

install_globals(GlobalObj) ->
    ?H:ensure_table(),
    case ?H:state_get(installed_global_obj) of
        GlobalObj ->
            ok;
        _ ->
            try ets:delete_all_objects(sunbeam_node_state) catch _:_ -> ok end,
            ?H:pt_clear_all(),
            ?H:state_put(installed_global_obj, GlobalObj)
    end,
    %% Core Node globals (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"process">>, false, fun() -> sunbeam_node_process:process_object() end),
    safe_set_global(GlobalObj, <<"Buffer">>, false, fun() -> sunbeam_node_buffer:buffer_ctor() end),
    safe_set_global(GlobalObj, <<"console">>, false, fun() -> sunbeam_node_console:console_object() end),
    safe_set_global(GlobalObj, <<"DOMException">>, false, fun() -> sunbeam_node_buffer:dom_exception_ctor() end),
    safe_set_global(GlobalObj, <<"atob">>, true, fun() -> sunbeam_node_buffer:atob_fn() end),
    safe_set_global(GlobalObj, <<"btoa">>, true, fun() -> sunbeam_node_buffer:btoa_fn() end),

    %% Timers (enumerable in Node v24)
    safe_set_global(GlobalObj, <<"setTimeout">>, true, fun() -> sunbeam_node_timers:set_timeout_fn() end),
    safe_set_global(GlobalObj, <<"clearTimeout">>, true, fun() -> sunbeam_node_timers:clear_timeout_fn() end),
    safe_set_global(GlobalObj, <<"setInterval">>, true, fun() -> sunbeam_node_timers:set_interval_fn() end),
    safe_set_global(GlobalObj, <<"clearInterval">>, true, fun() -> sunbeam_node_timers:clear_interval_fn() end),
    safe_set_global(GlobalObj, <<"setImmediate">>, true, fun() -> sunbeam_node_timers:set_immediate_fn() end),
    safe_set_global(GlobalObj, <<"clearImmediate">>, true, fun() -> sunbeam_node_timers:clear_immediate_fn() end),

    %% URL & Encoding (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"URL">>, false, fun() -> sunbeam_node_url:url_ctor() end),
    safe_set_global(GlobalObj, <<"URLSearchParams">>, false, fun() -> sunbeam_node_url:url_search_params_ctor() end),
    safe_set_global(GlobalObj, <<"TextEncoder">>, false, fun() -> sunbeam_node_util:text_encoder_ctor() end),
    safe_set_global(GlobalObj, <<"TextDecoder">>, false, fun() -> sunbeam_node_util:text_decoder_ctor() end),

    %% Events & Abort (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Event">>, false, fun() -> sunbeam_node_events:event_ctor() end),
    safe_set_global(GlobalObj, <<"CustomEvent">>, false, fun() -> sunbeam_node_events:custom_event_ctor() end),
    safe_set_global(GlobalObj, <<"EventTarget">>, false, fun() -> sunbeam_node_events:event_target_ctor() end),
    safe_set_global(GlobalObj, <<"AbortController">>, false, fun() -> sunbeam_node_events:abort_controller_ctor() end),
    safe_set_global(GlobalObj, <<"AbortSignal">>, false, fun() -> sunbeam_node_events:abort_signal_ctor() end),

    %% Fetch / HTTP Web APIs (fetch is enumerable; classes non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Headers">>, false, fun() -> sunbeam_node_http:headers_ctor() end),
    safe_set_global(GlobalObj, <<"Request">>, false, fun() -> sunbeam_node_http:request_ctor() end),
    safe_set_global(GlobalObj, <<"Response">>, false, fun() -> sunbeam_node_http:response_ctor() end),
    safe_set_global(GlobalObj, <<"FormData">>, false, fun() -> sunbeam_node_http:form_data_ctor() end),
    safe_set_global(GlobalObj, <<"fetch">>, true, fun() -> sunbeam_node_http:fetch_fn() end),

    %% Blob / File (non-enumerable in Node v24)
    safe_set_global(GlobalObj, <<"Blob">>, false, fun() -> sunbeam_node_buffer:blob_ctor() end),
    safe_set_global(GlobalObj, <<"File">>, false, fun() -> sunbeam_node_buffer:file_ctor() end),

    %% Web Streams (all 17 classes, exact same references as require('stream/web'), non-enumerable in Node v24)
    WebStreams = try sunbeam_node_stream:web_exports() catch _:_ -> undefined end,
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
    safe_set_global(GlobalObj, <<"crypto">>, true, fun() -> sunbeam_node_crypto:webcrypto_object() end),
    safe_set_global(GlobalObj, <<"performance">>, true, fun() -> sunbeam_node_concurrency:performance_object() end),
    safe_set_global(GlobalObj, <<"MessageChannel">>, false, fun() -> sunbeam_node_concurrency:message_channel_ctor() end),
    safe_set_global(GlobalObj, <<"MessagePort">>, false, fun() -> sunbeam_node_concurrency:message_port_ctor() end),
    ok.

safe_set_global(GlobalObj, NameBin, Enumerable, ValThunk) ->
    try
        Val = ValThunk(),
        sunbeam_js:define_property(GlobalObj, NameBin, #{
            value => Val,
            writable => true,
            enumerable => Enumerable,
            configurable => true
        })
    catch
        _:_ -> ok
    end.
