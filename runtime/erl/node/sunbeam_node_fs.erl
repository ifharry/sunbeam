%%%-------------------------------------------------------------------
%%% @doc Node.js `fs` and `fs/promises` stdlib modules backed by OTP `file`.
%%% @end
%%%-------------------------------------------------------------------
-module(sunbeam_node_fs).

-include_lib("kernel/include/file.hrl").

-export([
    exports/0,
    promises_exports/0
]).

-define(H, sunbeam_node_helpers).
-define(EV, sunbeam_node_events).
-define(ST, sunbeam_node_stream).
-define(BUF, sunbeam_node_buffer).
-define(PATH, sunbeam_node_path).

%% POSIX constants
-define(F_OK, 0).
-define(X_OK, 1).
-define(W_OK, 2).
-define(R_OK, 4).

-define(O_RDONLY, 0).
-define(O_WRONLY, 1).
-define(O_RDWR, 2).
-define(O_CREAT, 64).
-define(O_EXCL, 128).
-define(O_NOCTTY, 256).
-define(O_TRUNC, 512).
-define(O_APPEND, 1024).
-define(O_DIRECTORY, 65536).
-define(O_NOFOLLOW, 131072).
-define(O_SYNC, 1052672).

-define(COPYFILE_EXCL, 1).
-define(COPYFILE_FICLONE, 2).
-define(COPYFILE_FICLONE_FORCE, 4).

%%====================================================================
%% Module Exports
%%====================================================================

exports() ->
    case ?H:state_get(mod_fs) of
        undefined ->
            Consts = build_constants(),
            Proms = promises_exports(),
            Mod = ?H:make_module([
                {<<"constants">>, Consts},
                {<<"F_OK">>, ?F_OK},
                {<<"R_OK">>, ?R_OK},
                {<<"W_OK">>, ?W_OK},
                {<<"X_OK">>, ?X_OK},
                {<<"promises">>, Proms},

                %% Sync APIs
                {<<"readFileSync">>, ?H:fn(fun(_, A) ->
                    do_read_file(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"readFileSync">>, 2)},
                {<<"writeFileSync">>, ?H:fn(fun(_, A) ->
                    do_write_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"writeFileSync">>, 3)},
                {<<"appendFileSync">>, ?H:fn(fun(_, A) ->
                    do_append_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"appendFileSync">>, 3)},
                {<<"existsSync">>, ?H:fn(fun(_, A) ->
                    do_exists(?H:arg(A, 0))
                end, <<"existsSync">>, 1)},
                {<<"statSync">>, ?H:fn(fun(_, A) ->
                    do_stat(?H:arg(A, 0), ?H:arg(A, 1), false)
                end, <<"statSync">>, 2)},
                {<<"lstatSync">>, ?H:fn(fun(_, A) ->
                    do_stat(?H:arg(A, 0), ?H:arg(A, 1), true)
                end, <<"lstatSync">>, 2)},
                {<<"mkdirSync">>, ?H:fn(fun(_, A) ->
                    do_mkdir(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"mkdirSync">>, 2)},
                {<<"readdirSync">>, ?H:fn(fun(_, A) ->
                    do_readdir(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"readdirSync">>, 2)},
                {<<"rmSync">>, ?H:fn(fun(_, A) ->
                    do_rm(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"rmSync">>, 2)},
                {<<"unlinkSync">>, ?H:fn(fun(_, A) ->
                    do_unlink(?H:arg(A, 0))
                end, <<"unlinkSync">>, 1)},
                {<<"rmdirSync">>, ?H:fn(fun(_, A) ->
                    do_rmdir(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"rmdirSync">>, 2)},
                {<<"renameSync">>, ?H:fn(fun(_, A) ->
                    do_rename(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"renameSync">>, 2)},
                {<<"copyFileSync">>, ?H:fn(fun(_, A) ->
                    do_copy_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2, 0))
                end, <<"copyFileSync">>, 3)},
                {<<"cpSync">>, ?H:fn(fun(_, A) ->
                    do_cp(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"cpSync">>, 3)},
                {<<"chmodSync">>, ?H:fn(fun(_, A) ->
                    do_chmod(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"chmodSync">>, 2)},
                {<<"realpathSync">>, ?H:fn(fun(_, A) ->
                    do_realpath(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"realpathSync">>, 2)},
                {<<"readlinkSync">>, ?H:fn(fun(_, A) ->
                    do_readlink(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"readlinkSync">>, 2)},
                {<<"symlinkSync">>, ?H:fn(fun(_, A) ->
                    do_symlink(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"symlinkSync">>, 3)},
                {<<"linkSync">>, ?H:fn(fun(_, A) ->
                    do_link(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"linkSync">>, 2)},
                {<<"mkdtempSync">>, ?H:fn(fun(_, A) ->
                    do_mkdtemp(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"mkdtempSync">>, 2)},
                {<<"accessSync">>, ?H:fn(fun(_, A) ->
                    do_access(?H:arg(A, 0), ?H:arg(A, 1, ?F_OK))
                end, <<"accessSync">>, 2)},
                {<<"truncateSync">>, ?H:fn(fun(_, A) ->
                    do_truncate(?H:arg(A, 0), ?H:arg(A, 1, 0))
                end, <<"truncateSync">>, 2)},

                %% Low-level FD sync APIs
                {<<"openSync">>, ?H:fn(fun(_, A) ->
                    do_open(?H:arg(A, 0), ?H:arg(A, 1, <<"r">>), ?H:arg(A, 2, 8#666))
                end, <<"openSync">>, 3)},
                {<<"readSync">>, ?H:fn(fun(_, A) ->
                    do_read_fd(?H:arg(A, 0), ?H:arg(A, 1), lists:nthtail(min(2, length(A)), A))
                end, <<"readSync">>, 5)},
                {<<"writeSync">>, ?H:fn(fun(_, A) ->
                    do_write_fd(?H:arg(A, 0), ?H:arg(A, 1), lists:nthtail(min(2, length(A)), A))
                end, <<"writeSync">>, 5)},
                {<<"fstatSync">>, ?H:fn(fun(_, A) ->
                    do_fstat(?H:arg(A, 0))
                end, <<"fstatSync">>, 2)},
                {<<"fsyncSync">>, ?H:fn(fun(_, A) ->
                    do_fsync(?H:arg(A, 0))
                end, <<"fsyncSync">>, 1)},
                {<<"ftruncateSync">>, ?H:fn(fun(_, A) ->
                    do_ftruncate(?H:arg(A, 0), ?H:arg(A, 1, 0))
                end, <<"ftruncateSync">>, 2)},
                {<<"closeSync">>, ?H:fn(fun(_, A) ->
                    do_close(?H:arg(A, 0))
                end, <<"closeSync">>, 1)},

                %% Callback-based Async APIs
                {<<"readFile">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_read_file(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"readFile">>, 3)},
                {<<"writeFile">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_write_file(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2)) end, Cb)
                end, <<"writeFile">>, 4)},
                {<<"appendFile">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_append_file(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2)) end, Cb)
                end, <<"appendFile">>, 4)},
                {<<"exists">>, ?H:fn(fun(_, A) ->
                    Path = ?H:arg(A, 0),
                    Cb = ?H:arg(A, 1),
                    spawn_async_cb(fun() ->
                        Res = do_exists(Path),
                        {raw, [Res]}
                    end, Cb)
                end, <<"exists">>, 2)},
                {<<"stat">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_stat(?H:arg(Args, 0), ?H:arg(Args, 1), false) end, Cb)
                end, <<"stat">>, 3)},
                {<<"lstat">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_stat(?H:arg(Args, 0), ?H:arg(Args, 1), true) end, Cb)
                end, <<"lstat">>, 3)},
                {<<"mkdir">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_mkdir(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"mkdir">>, 3)},
                {<<"readdir">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_readdir(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"readdir">>, 3)},
                {<<"rm">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_rm(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"rm">>, 3)},
                {<<"unlink">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_unlink(?H:arg(Args, 0)) end, Cb)
                end, <<"unlink">>, 2)},
                {<<"rmdir">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_rmdir(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"rmdir">>, 3)},
                {<<"rename">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_rename(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"rename">>, 3)},
                {<<"copyFile">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_copy_file(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2, 0)) end, Cb)
                end, <<"copyFile">>, 4)},
                {<<"cp">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_cp(?H:arg(Args, 0), ?H:arg(Args, 1), ?H:arg(Args, 2)) end, Cb)
                end, <<"cp">>, 4)},
                {<<"chmod">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_chmod(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"chmod">>, 3)},
                {<<"realpath">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_realpath(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"realpath">>, 3)},
                {<<"readlink">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_readlink(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"readlink">>, 3)},
                {<<"symlink">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_symlink(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"symlink">>, 4)},
                {<<"link">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_link(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"link">>, 3)},
                {<<"mkdtemp">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_mkdtemp(?H:arg(Args, 0), ?H:arg(Args, 1)) end, Cb)
                end, <<"mkdtemp">>, 3)},
                {<<"access">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_access(?H:arg(Args, 0), ?H:arg(Args, 1, ?F_OK)) end, Cb)
                end, <<"access">>, 3)},
                {<<"truncate">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_truncate(?H:arg(Args, 0), ?H:arg(Args, 1, 0)) end, Cb)
                end, <<"truncate">>, 3)},
                {<<"open">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_open(?H:arg(Args, 0), ?H:arg(Args, 1, <<"r">>), ?H:arg(Args, 2, 8#666)) end, Cb)
                end, <<"open">>, 4)},
                {<<"read">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    Buf = ?H:arg(Args, 1),
                    spawn_async_cb(fun() ->
                        N = do_read_fd(?H:arg(Args, 0), Buf, lists:nthtail(min(2, length(Args)), Args)),
                        {raw, [null, N, Buf]}
                    end, Cb)
                end, <<"read">>, 6)},
                {<<"write">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    Data = ?H:arg(Args, 1),
                    spawn_async_cb(fun() ->
                        N = do_write_fd(?H:arg(Args, 0), Data, lists:nthtail(min(2, length(Args)), Args)),
                        {raw, [null, N, Data]}
                    end, Cb)
                end, <<"write">>, 6)},
                {<<"fstat">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb(fun() -> do_fstat(?H:arg(Args, 0)) end, Cb)
                end, <<"fstat">>, 3)},
                {<<"fsync">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_fsync(?H:arg(Args, 0)) end, Cb)
                end, <<"fsync">>, 2)},
                {<<"close">>, ?H:fn(fun(_, A) ->
                    {Args, Cb} = split_cb(A),
                    run_cb_void(fun() -> do_close(?H:arg(Args, 0)) end, Cb)
                end, <<"close">>, 2)},

                %% Streams, Classes & Watchers
                {<<"ReadStream">>, read_stream_ctor()},
                {<<"FileReadStream">>, read_stream_ctor()},
                {<<"WriteStream">>, write_stream_ctor()},
                {<<"FileWriteStream">>, write_stream_ctor()},
                {<<"Stats">>, stats_ctor()},
                {<<"Dirent">>, dirent_ctor()},
                {<<"createReadStream">>, ?H:fn(fun(_, A) ->
                    do_create_read_stream(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"createReadStream">>, 2)},
                {<<"createWriteStream">>, ?H:fn(fun(_, A) ->
                    do_create_write_stream(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"createWriteStream">>, 2)},
                {<<"watch">>, ?H:fn(fun(_, A) ->
                    do_watch(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"watch">>, 3)},
                {<<"watchFile">>, ?H:fn(fun(_, A) ->
                    do_watch_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2))
                end, <<"watchFile">>, 3)},
                {<<"unwatchFile">>, ?H:fn(fun(_, A) ->
                    do_unwatch_file(?H:arg(A, 0), ?H:arg(A, 1))
                end, <<"unwatchFile">>, 2)}
            ]),
            ?H:state_put(mod_fs, Mod),
            Mod;
        Cached ->
            Cached
    end.

promises_exports() ->
    case ?H:state_get(mod_fs_promises) of
        undefined ->
            Consts = build_constants(),
            Mod = ?H:make_module([
                {<<"constants">>, Consts},
                {<<"readFile">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_read_file(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"readFile">>, 2)},
                {<<"writeFile">>, ?H:fn(fun(_, A) ->
                    run_promise(fun() -> do_write_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2)) end)
                end, <<"writeFile">>, 3)},
                {<<"appendFile">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_append_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2)) end)
                end, <<"appendFile">>, 3)},
                {<<"stat">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_stat(?H:arg(A, 0), ?H:arg(A, 1), false) end)
                end, <<"stat">>, 2)},
                {<<"lstat">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_stat(?H:arg(A, 0), ?H:arg(A, 1), true) end)
                end, <<"lstat">>, 2)},
                {<<"mkdir">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_mkdir(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"mkdir">>, 2)},
                {<<"readdir">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_readdir(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"readdir">>, 2)},
                {<<"rm">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_rm(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"rm">>, 2)},
                {<<"unlink">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_unlink(?H:arg(A, 0)) end)
                end, <<"unlink">>, 1)},
                {<<"rmdir">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_rmdir(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"rmdir">>, 2)},
                {<<"rename">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_rename(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"rename">>, 2)},
                {<<"copyFile">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_copy_file(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2, 0)) end)
                end, <<"copyFile">>, 3)},
                {<<"cp">>, ?H:fn(fun(_, A) ->
                    run_promise(fun() -> do_cp(?H:arg(A, 0), ?H:arg(A, 1), ?H:arg(A, 2)) end)
                end, <<"cp">>, 3)},
                {<<"chmod">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_chmod(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"chmod">>, 2)},
                {<<"realpath">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_realpath(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"realpath">>, 2)},
                {<<"readlink">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_readlink(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"readlink">>, 2)},
                {<<"symlink">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_symlink(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"symlink">>, 3)},
                {<<"link">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_link(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"link">>, 2)},
                {<<"mkdtemp">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_mkdtemp(?H:arg(A, 0), ?H:arg(A, 1)) end)
                end, <<"mkdtemp">>, 2)},
                {<<"access">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_access(?H:arg(A, 0), ?H:arg(A, 1, ?F_OK)) end)
                end, <<"access">>, 2)},
                {<<"truncate">>, ?H:fn(fun(_, A) ->
                    run_promise_inline(fun() -> do_truncate(?H:arg(A, 0), ?H:arg(A, 1, 0)) end)
                end, <<"truncate">>, 2)},
                {<<"open">>, ?H:fn(fun(_, A) ->
                    run_promise(fun() ->
                        Fd = do_open(?H:arg(A, 0), ?H:arg(A, 1, <<"r">>), ?H:arg(A, 2, 8#666)),
                        make_file_handle(Fd)
                    end)
                end, <<"open">>, 3)}
            ]),
            ?H:state_put(mod_fs_promises, Mod),
            Mod;
        Cached ->
            Cached
    end.

%%====================================================================
%% Async Dispatch Helpers
%%====================================================================

run_promise_inline(Thunk) ->
    try
        Val = Thunk(),
        ?H:resolved_promise(Val)
    catch
        throw:{ts_throw, Err} ->
            ?H:rejected_promise(Err);
        Class:Reason:Stack ->
            ?H:rejected_promise(sunbeam_rt:catch_error(Class, Reason, Stack))
    end.

run_promise(Thunk) ->
    sunbeam_rt:escape_req_arena(),
    Promise = sunbeam_builtins:promise_new(),
    sunbeam_event_loop:enter_active_proc(),
    spawn(fun() ->
        try
            Val = Thunk(),
            sunbeam_builtins:promise_resolve(Promise, Val)
        catch
            throw:{ts_throw, Err} ->
                sunbeam_builtins:promise_reject(Promise, Err);
            Class:Reason:Stack ->
                sunbeam_builtins:promise_reject(Promise, sunbeam_rt:catch_error(Class, Reason, Stack))
        after
            sunbeam_event_loop:leave_active_proc()
        end
    end),
    Promise.

split_cb(Args) when is_list(Args), length(Args) > 0 ->
    Last = lists:last(Args),
    case ?H:is_callable(Last) of
        true -> {lists:droplast(Args), Last};
        false -> {Args, undefined}
    end;
split_cb(Args) ->
    {Args, undefined}.

run_cb(Thunk, Cb) ->
    spawn_async_cb(fun() ->
        Res = Thunk(),
        {ok, Res}
    end, Cb).

run_cb_void(Thunk, Cb) ->
    spawn_async_cb(fun() ->
        _ = Thunk(),
        void
    end, Cb).

spawn_async_cb(Thunk, Cb) ->
    sunbeam_rt:escape_req_arena(),
    Ref = erlang:unique_integer([positive]),
    ?H:event_loop_ref(Ref),
    spawn(fun() ->
        Outcome = try
            Thunk()
        catch
            throw:{ts_throw, Err} -> {err, Err};
            Class:Reason -> {err, ?H:make_error(<<"Error">>, iolist_to_binary(io_lib:format("~p:~p", [Class, Reason])))}
        end,
        ?H:post_callback(fun() ->
            ?H:event_loop_unref(Ref),
            case ?H:is_callable(Cb) of
                false -> ok;
                true ->
                    case Outcome of
                        {ok, Val} -> ?H:call(Cb, undefined, [null, Val]);
                        void -> ?H:call(Cb, undefined, [null]);
                        {raw, CbArgs} -> ?H:call(Cb, undefined, CbArgs);
                        {err, ErrVal} -> ?H:call(Cb, undefined, [ErrVal])
                    end
            end
        end)
    end),
    undefined.

%%====================================================================
%% Path & Option Parsing
%%====================================================================

to_path_bin(Val) when is_binary(Val) ->
    Val;
to_path_bin({ts_buf, _} = Buf) ->
    ?BUF:get_bytes(Buf);
to_path_bin({ts_typed_arr, _} = TA) ->
    ?BUF:get_bytes(TA);
to_path_bin({ts_obj, _} = Obj) ->
    case ?BUF:is_buffer(Obj) of
        true -> ?BUF:get_bytes(Obj);
        false ->
            case ?H:get(Obj, <<"href">>) of
                <<"file://", Rest/binary>> -> percent_decode(Rest);
                _ -> ?H:to_bin(Obj)
            end
    end;
to_path_bin(Val) ->
    case ?H:is_nullish(Val) of
        true -> ?H:throw_type_error(<<"The \"path\" argument must be of type string or an instance of Buffer or URL">>);
        false -> ?H:to_bin(Val)
    end.

to_path_str(PathBin) ->
    case unicode:characters_to_list(PathBin, utf8) of
        L when is_list(L) -> L;
        _ -> binary_to_list(PathBin)
    end.

percent_decode(Bin) ->
    percent_decode(Bin, <<>>).

percent_decode(<<>>, Acc) -> Acc;
percent_decode(<<$%, H1:8, H2:8, Rest/binary>>, Acc) ->
    try
        Byte = list_to_integer([H1, H2], 16),
        percent_decode(Rest, <<Acc/binary, Byte:8>>)
    catch
        _:_ -> percent_decode(Rest, <<Acc/binary, $%, H1:8, H2:8>>)
    end;
percent_decode(<<C:8, Rest/binary>>, Acc) ->
    percent_decode(Rest, <<Acc/binary, C:8>>).

opt_encoding(Opts) when is_binary(Opts) ->
    Opts;
opt_encoding(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> undefined;
        false ->
            case ?H:get(Opts, <<"encoding">>) of
                undefined -> undefined;
                null -> undefined;
                E -> ?H:to_bin(E)
            end
    end.

opt_bool(Opts, Key, Default) ->
    case ?H:is_nullish(Opts) of
        true -> Default;
        false ->
            case is_binary(Opts) of
                true -> Default;
                false ->
                    case ?H:get(Opts, Key) of
                        undefined -> Default;
                        Val -> ?H:to_bool(Val)
                    end
            end
    end.

opt_flag(Opts, Default) ->
    case ?H:is_nullish(Opts) of
        true -> Default;
        false ->
            case is_binary(Opts) of
                true -> Default;
                false ->
                    case ?H:get(Opts, <<"flag">>) of
                        undefined -> Default;
                        null -> Default;
                        F -> F
                    end
            end
    end.

opt_mode(Opts) ->
    case ?H:is_nullish(Opts) of
        true -> undefined;
        false ->
            case is_integer(Opts) of
                true -> Opts;
                false ->
                    case is_binary(Opts) of
                        true -> undefined;
                        false ->
                            case ?H:get(Opts, <<"mode">>) of
                                undefined -> undefined;
                                M -> parse_mode(M)
                            end
                    end
            end
    end.

parse_mode(M) when is_integer(M) -> M;
parse_mode(M) when is_float(M) -> trunc(M);
parse_mode(M) when is_binary(M) ->
    try list_to_integer(binary_to_list(string:trim(M)), 8)
    catch _:_ -> 8#666
    end;
parse_mode(_) -> 8#666.

%%====================================================================
%% Core File Operations
%%====================================================================

do_read_file(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    Enc = opt_encoding(Opts),
    ReadRes = case ?H:nif_loaded() of
        true -> sunbeam_nif:fs_read_file(PathBin);
        false -> prim_file:read_file(PathBin)
    end,
    case ReadRes of
        {ok, Bin} ->
            case Enc of
                undefined -> ?BUF:from_binary(Bin);
                _ -> ?H:from_bytes(Bin, Enc)
            end;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"open">>, PathBin)
    end.

do_write_file(PathVal, Data, Opts) ->
    PathBin = to_path_bin(PathVal),
    Enc = case opt_encoding(Opts) of
        undefined -> <<"utf8">>;
        E -> E
    end,
    Flag = opt_flag(Opts, <<"w">>),
    Bytes = case Data of
        B when is_binary(B), (Enc =:= <<"utf8">> orelse Enc =:= <<"utf-8">>) -> B;
        {ts_buf, _} -> ?BUF:get_bytes(Data);
        _ -> ?H:to_bytes(Data, Enc)
    end,
    Modes = flag_to_file_modes(Flag, write),
    case open_write_replace(PathBin, Modes, Bytes) of
        ok ->
            case opt_mode(Opts) of
                undefined -> ok;
                Mode -> _ = file:change_mode(PathBin, Mode)
            end,
            undefined;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"open">>, PathBin)
    end.

open_write_replace(PathBin, Modes, Bytes) ->
    case lists:member(exclusive, Modes) of
        true ->
            case file:open(PathBin, [raw, binary | Modes]) of
                {ok, Io} ->
                    Res = file:write(Io, Bytes),
                    _ = file:close(Io),
                    Res;
                Err -> Err
            end;
        false ->
            case lists:member(append, Modes) of
                true ->
                    case ?H:nif_loaded() of
                        true -> sunbeam_nif:fs_append_file(PathBin, Bytes);
                        false -> file:write_file(PathBin, Bytes, [append])
                    end;
                false ->
                    case ?H:nif_loaded() of
                        true -> sunbeam_nif:fs_write_file(PathBin, Bytes);
                        false -> prim_file:write_file(PathBin, Bytes)
                    end
            end
    end.

do_append_file(PathVal, Data, Opts) ->
    PathBin = to_path_bin(PathVal),
    Enc = case opt_encoding(Opts) of
        undefined -> <<"utf8">>;
        E -> E
    end,
    Bytes = ?H:to_bytes(Data, Enc),
    Res = case ?H:nif_loaded() of
        true -> sunbeam_nif:fs_append_file(PathBin, Bytes);
        false -> file:write_file(PathBin, Bytes, [append])
    end,
    case Res of
        ok ->
            case opt_mode(Opts) of
                undefined -> ok;
                Mode -> _ = file:change_mode(PathBin, Mode)
            end,
            undefined;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"open">>, PathBin)
    end.

do_exists(PathVal) ->
    case ?H:is_nullish(PathVal) of
        true -> false;
        false ->
            try
                PathBin = to_path_bin(PathVal),
                case ?H:nif_loaded() of
                    true -> sunbeam_nif:fs_exists(PathBin);
                    false ->
                        case prim_file:read_file_info(PathBin, [{time, posix}]) of
                            {ok, _} -> true;
                            _ -> false
                        end
                end
            catch
                _:_ -> false
            end
    end.

do_stat(PathVal, Opts, IsLstat) ->
    PathBin = to_path_bin(PathVal),
    ThrowIfNoEntry = opt_bool(Opts, <<"throwIfNoEntry">>, true),
    case ?H:nif_loaded() of
        true ->
            NifRes = case IsLstat of
                true -> sunbeam_nif:fs_lstat_full(PathBin);
                false -> sunbeam_nif:fs_stat_full(PathBin)
            end,
            case NifRes of
                {ok, StatTuple} ->
                    make_stats_from_nif(StatTuple);
                {error, enoent} when not ThrowIfNoEntry ->
                    undefined;
                {error, Reason} ->
                    Syscall = case IsLstat of true -> <<"lstat">>; false -> <<"stat">> end,
                    ?H:throw_posix(Reason, Syscall, PathBin)
            end;
        false ->
            Res = case IsLstat of
                true -> prim_file:read_link_info(PathBin, [{time, posix}]);
                false -> prim_file:read_file_info(PathBin, [{time, posix}])
            end,
            case Res of
                {ok, FI} ->
                    make_stats(FI);
                {error, enoent} when not ThrowIfNoEntry ->
                    undefined;
                {error, Reason} ->
                    Syscall = case IsLstat of true -> <<"lstat">>; false -> <<"stat">> end,
                    ?H:throw_posix(Reason, Syscall, PathBin)
            end
    end.

make_stats_from_nif({_Type, Size, Mode, Uid, Gid, AtimeMs, MtimeMs, CtimeMs, BirthMs, Dev, Ino, Nlink, Rdev, Blksize, Blocks}) ->
    ?H:new_obj_proto(stats_proto(), [
        {<<"dev">>, Dev},
        {<<"mode">>, Mode},
        {<<"nlink">>, Nlink},
        {<<"uid">>, Uid},
        {<<"gid">>, Gid},
        {<<"rdev">>, Rdev},
        {<<"blksize">>, Blksize},
        {<<"ino">>, Ino},
        {<<"size">>, Size},
        {<<"blocks">>, Blocks},
        {<<"atimeMs">>, AtimeMs},
        {<<"mtimeMs">>, MtimeMs},
        {<<"ctimeMs">>, CtimeMs},
        {<<"birthtimeMs">>, BirthMs}
    ]).

make_stats(#file_info{
    size = Size,
    type = Type,
    mode = Mode0,
    atime = Atime,
    mtime = Mtime,
    ctime = Ctime,
    uid = Uid,
    gid = Gid,
    inode = Inode,
    links = Links,
    major_device = Dev,
    minor_device = Rdev
}) ->
    AtimeMs = posix_to_ms(Atime),
    MtimeMs = posix_to_ms(Mtime),
    CtimeMs = posix_to_ms(Ctime),
    BirthMs = CtimeMs,
    %% Ensure POSIX file type bits are encoded in Mode for Stats.prototype.is*()
    Mode = case Mode0 band 8#170000 of
        0 ->
            TypeBits = case Type of
                regular -> 8#100000;
                directory -> 8#040000;
                symlink -> 8#120000;
                device -> 8#020000;
                _ -> 0
            end,
            Mode0 bor TypeBits;
        _ -> Mode0
    end,
    ?H:new_obj_proto(stats_proto(), [
        {<<"dev">>, Dev},
        {<<"mode">>, Mode},
        {<<"nlink">>, Links},
        {<<"uid">>, Uid},
        {<<"gid">>, Gid},
        {<<"rdev">>, Rdev},
        {<<"blksize">>, 4096},
        {<<"ino">>, Inode},
        {<<"size">>, Size},
        {<<"blocks">>, (Size + 511) div 512},
        {<<"atimeMs">>, AtimeMs},
        {<<"mtimeMs">>, MtimeMs},
        {<<"ctimeMs">>, CtimeMs},
        {<<"birthtimeMs">>, BirthMs}
    ]).

posix_to_ms(Sec) when is_integer(Sec) -> Sec * 1000;
posix_to_ms(Sec) when is_float(Sec) -> Sec * 1000.0;
posix_to_ms(_) -> 0.

make_js_date(Ms) ->
    try
        DateCtor = sunbeam_rt:get_global(<<"Date">>),
        case ?H:is_nullish(DateCtor) of
            false -> ?H:construct(DateCtor, [Ms]);
            true -> Ms
        end
    catch
        _:_ -> Ms
    end.

do_mkdir(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Recursive = opt_bool(Opts, <<"recursive">>, false),
    ModeOpt = opt_mode(Opts),
    case Recursive of
        false ->
            case file:make_dir(PathStr) of
                ok ->
                    maybe_chmod(PathStr, ModeOpt),
                    undefined;
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"mkdir">>, PathBin)
            end;
        true ->
            mkdir_recursive(PathBin, ModeOpt)
    end.

mkdir_recursive(PathBin, ModeOpt) ->
    Norm = ?PATH:posix_normalize(PathBin),
    case file:read_file_info(to_path_str(Norm)) of
        {ok, #file_info{type = directory}} ->
            undefined;
        {ok, _} ->
            ?H:throw_posix(eexist, <<"mkdir">>, PathBin);
        {error, _} ->
            mkdir_parents(Norm, ModeOpt)
    end.

mkdir_parents(DirBin, ModeOpt) ->
    DirStr = to_path_str(DirBin),
    case file:read_file_info(DirStr) of
        {ok, #file_info{type = directory}} ->
            undefined;
        {ok, _} ->
            ?H:throw_posix(eexist, <<"mkdir">>, DirBin);
        {error, _} ->
            Parent = ?PATH:posix_dirname(DirBin),
            FirstCreated = case Parent =:= DirBin orelse Parent =:= <<".">> orelse Parent =:= <<>> of
                true -> undefined;
                false -> mkdir_parents(Parent, ModeOpt)
            end,
            case file:make_dir(DirStr) of
                ok ->
                    maybe_chmod(DirStr, ModeOpt),
                    case FirstCreated of
                        undefined -> DirBin;
                        _ -> FirstCreated
                    end;
                {error, eexist} ->
                    case file:read_file_info(DirStr) of
                        {ok, #file_info{type = directory}} -> FirstCreated;
                        _ -> ?H:throw_posix(eexist, <<"mkdir">>, DirBin)
                    end;
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"mkdir">>, DirBin)
            end
    end.

maybe_chmod(_PathStr, undefined) -> ok;
maybe_chmod(PathStr, Mode) -> _ = file:change_mode(PathStr, Mode), ok.

do_readdir(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    WithFileTypes = opt_bool(Opts, <<"withFileTypes">>, false),
    Recursive = opt_bool(Opts, <<"recursive">>, false),
    Enc = opt_encoding(Opts),
    case not WithFileTypes andalso not Recursive andalso
         (Enc =:= undefined orelse Enc =:= <<"utf8">> orelse Enc =:= <<"utf-8">>) andalso
         ?H:nif_loaded() of
        true ->
            case sunbeam_nif:fs_readdir(PathBin) of
                {ok, NameBins} ->
                    ?H:list_to_arr(lists:sort(NameBins));
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"scandir">>, PathBin)
            end;
        false ->
            PathStr = to_path_str(PathBin),
            case file:list_dir(PathStr) of
                {ok, Names} ->
                    Sorted = lists:sort(Names),
                    Items = collect_readdir_entries(PathBin, <<>>, Sorted, WithFileTypes, Recursive, Enc),
                    ?H:list_to_arr(Items);
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"scandir">>, PathBin)
            end
    end.

collect_readdir_entries(_BasePath, _RelPrefix, [], _WithTypes, _Rec, _Enc) ->
    [];
collect_readdir_entries(BasePath, RelPrefix, [NameStr | Rest], WithTypes, Rec, Enc) ->
    NameBin = unicode:characters_to_binary(NameStr, utf8),
    RelBin = case RelPrefix of
        <<>> -> NameBin;
        _ -> <<RelPrefix/binary, "/", NameBin/binary>>
    end,
    ParentDirBin = case RelPrefix of
        <<>> -> BasePath;
        _ -> ?PATH:posix_join([BasePath, RelPrefix])
    end,
    FullPathBin = ?PATH:posix_join([BasePath, RelBin]),
    FullPathStr = to_path_str(FullPathBin),
    Entry = case WithTypes of
        true ->
            make_dirent(format_name_enc(NameBin, Enc), ParentDirBin, FullPathStr);
        false ->
            format_name_enc(RelBin, Enc)
    end,
    SubEntries = case Rec of
        false -> [];
        true ->
            case file:read_link_info(FullPathStr) of
                {ok, #file_info{type = directory}} ->
                    case file:list_dir(FullPathStr) of
                        {ok, SubNames} ->
                            collect_readdir_entries(BasePath, RelBin, lists:sort(SubNames), WithTypes, true, Enc);
                        _ -> []
                    end;
                _ -> []
            end
    end,
    [Entry | SubEntries] ++ collect_readdir_entries(BasePath, RelPrefix, Rest, WithTypes, Rec, Enc).

format_name_enc(Bin, <<"buffer">>) -> ?H:from_bytes(Bin);
format_name_enc(Bin, undefined) -> Bin;
format_name_enc(Bin, Enc) -> ?H:from_bytes(Bin, Enc).

make_dirent(NameVal, ParentPathBin, FullPathStr) ->
    {Type, Mode} = case file:read_link_info(FullPathStr) of
        {ok, #file_info{type = T, mode = M}} -> {T, M};
        _ -> {other, 0}
    end,
    ModeMask = Mode band 8#170000,
    IsFile = (Type =:= regular),
    IsDir = (Type =:= directory),
    IsSymlink = (Type =:= symlink),
    IsFifo = (ModeMask =:= 8#010000),
    IsSocket = (ModeMask =:= 8#140000),
    IsBlockDev = (ModeMask =:= 8#060000),
    IsCharDev = (ModeMask =:= 8#020000) orelse (Type =:= device andalso not IsBlockDev),
    ?H:new_obj([
        {<<"name">>, NameVal},
        {<<"parentPath">>, ParentPathBin},
        {<<"path">>, ParentPathBin},
        {<<"isFile">>, ?H:fn(fun(_, _) -> IsFile end, <<"isFile">>, 0)},
        {<<"isDirectory">>, ?H:fn(fun(_, _) -> IsDir end, <<"isDirectory">>, 0)},
        {<<"isSymbolicLink">>, ?H:fn(fun(_, _) -> IsSymlink end, <<"isSymbolicLink">>, 0)},
        {<<"isFIFO">>, ?H:fn(fun(_, _) -> IsFifo end, <<"isFIFO">>, 0)},
        {<<"isSocket">>, ?H:fn(fun(_, _) -> IsSocket end, <<"isSocket">>, 0)},
        {<<"isBlockDevice">>, ?H:fn(fun(_, _) -> IsBlockDev end, <<"isBlockDevice">>, 0)},
        {<<"isCharacterDevice">>, ?H:fn(fun(_, _) -> IsCharDev end, <<"isCharacterDevice">>, 0)}
    ]).

do_rm(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Recursive = opt_bool(Opts, <<"recursive">>, false),
    Force = opt_bool(Opts, <<"force">>, false),
    case file:read_link_info(PathStr) of
        {error, enoent} when Force ->
            undefined;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"rm">>, PathBin);
        {ok, #file_info{type = directory}} ->
            case Recursive of
                false ->
                    ?H:throw_posix(eisdir, <<"rm">>, PathBin);
                true ->
                    case file:del_dir_r(PathStr) of
                        ok -> undefined;
                        {error, enoent} when Force -> undefined;
                        {error, Reason} -> ?H:throw_posix(Reason, <<"rm">>, PathBin)
                    end
            end;
        {ok, _} ->
            case file:delete(PathStr) of
                ok -> undefined;
                {error, enoent} when Force -> undefined;
                {error, Reason} -> ?H:throw_posix(Reason, <<"unlink">>, PathBin)
            end
    end.

do_unlink(PathVal) ->
    PathBin = to_path_bin(PathVal),
    case file:delete(to_path_str(PathBin)) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"unlink">>, PathBin)
    end.

do_rmdir(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Recursive = opt_bool(Opts, <<"recursive">>, false),
    Res = case Recursive of
        true -> file:del_dir_r(PathStr);
        false -> file:del_dir(PathStr)
    end,
    case Res of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"rmdir">>, PathBin)
    end.

do_rename(OldVal, NewVal) ->
    OldBin = to_path_bin(OldVal),
    NewBin = to_path_bin(NewVal),
    case file:rename(to_path_str(OldBin), to_path_str(NewBin)) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"rename">>, OldBin)
    end.

do_copy_file(SrcVal, DestVal, ModeVal) ->
    SrcBin = to_path_bin(SrcVal),
    DestBin = to_path_bin(DestVal),
    SrcStr = to_path_str(SrcBin),
    DestStr = to_path_str(DestBin),
    Flags = ?H:to_int(ModeVal, 0),
    case (Flags band ?COPYFILE_EXCL) =/= 0 of
        true ->
            case file:read_link_info(DestStr) of
                {ok, _} -> ?H:throw_posix(eexist, <<"copyfile">>, DestBin);
                _ -> ok
            end;
        false -> ok
    end,
    case file:copy(SrcStr, DestStr) of
        {ok, _Bytes} -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"copyfile">>, SrcBin)
    end.

do_cp(SrcVal, DestVal, Opts) ->
    SrcBin = to_path_bin(SrcVal),
    DestBin = to_path_bin(DestVal),
    Recursive = opt_bool(Opts, <<"recursive">>, false),
    Force = opt_bool(Opts, <<"force">>, true),
    ErrorOnExist = opt_bool(Opts, <<"errorOnExist">>, false),
    cp_entry(SrcBin, DestBin, Recursive, Force, ErrorOnExist),
    undefined.

cp_entry(SrcBin, DestBin, Recursive, Force, ErrorOnExist) ->
    SrcStr = to_path_str(SrcBin),
    DestStr = to_path_str(DestBin),
    case file:read_link_info(SrcStr) of
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"cp">>, SrcBin);
        {ok, #file_info{type = directory}} ->
            case Recursive of
                false -> ?H:throw_posix(eisdir, <<"cp">>, SrcBin);
                true ->
                    _ = mkdir_recursive(DestBin, undefined),
                    case file:list_dir(SrcStr) of
                        {ok, Names} ->
                            lists:foreach(fun(Name) ->
                                NBin = unicode:characters_to_binary(Name, utf8),
                                cp_entry(
                                    ?PATH:posix_join([SrcBin, NBin]),
                                    ?PATH:posix_join([DestBin, NBin]),
                                    true, Force, ErrorOnExist
                                )
                            end, Names);
                        {error, Reason} ->
                            ?H:throw_posix(Reason, <<"scandir">>, SrcBin)
                    end
            end;
        {ok, #file_info{type = symlink}} ->
            case file:read_link(SrcStr) of
                {ok, Target} ->
                    case file:read_link_info(DestStr) of
                        {ok, _} when not Force ->
                            case ErrorOnExist of
                                true -> ?H:throw_posix(eexist, <<"cp">>, DestBin);
                                false -> ok
                            end;
                        {ok, _} ->
                            _ = file:delete(DestStr),
                            case file:make_symlink(Target, DestStr) of
                                ok -> ok;
                                {error, Reason} -> ?H:throw_posix(Reason, <<"symlink">>, DestBin)
                            end;
                        _ ->
                            case file:make_symlink(Target, DestStr) of
                                ok -> ok;
                                {error, Reason} -> ?H:throw_posix(Reason, <<"symlink">>, DestBin)
                            end
                    end;
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"readlink">>, SrcBin)
            end;
        {ok, #file_info{mode = Mode}} ->
            case file:read_link_info(DestStr) of
                {ok, _} when not Force ->
                    case ErrorOnExist of
                        true -> ?H:throw_posix(eexist, <<"cp">>, DestBin);
                        false -> ok
                    end;
                _ ->
                    case file:copy(SrcStr, DestStr) of
                        {ok, _} -> _ = file:change_mode(DestStr, Mode), ok;
                        {error, Reason} -> ?H:throw_posix(Reason, <<"copyfile">>, SrcBin)
                    end
            end
    end.

do_chmod(PathVal, ModeVal) ->
    PathBin = to_path_bin(PathVal),
    Mode = parse_mode(ModeVal),
    case file:change_mode(to_path_str(PathBin), Mode) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"chmod">>, PathBin)
    end.

do_realpath(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    Abs = ?PATH:posix_resolve([PathBin]),
    Resolved = resolve_symlinks(Abs, 40),
    Enc = opt_encoding(Opts),
    format_name_enc(Resolved, Enc).

resolve_symlinks(PathBin, 0) ->
    ?H:throw_posix(eloop, <<"realpath">>, PathBin);
resolve_symlinks(PathBin, Depth) ->
    Segs = [S || S <- binary:split(PathBin, <<"/">>, [global]), S =/= <<>>],
    resolve_symlink_segs(<<"/">>, Segs, Depth).

resolve_symlink_segs(Cur, [], _Depth) ->
    case file:read_link_info(to_path_str(Cur)) of
        {ok, _} -> Cur;
        {error, Reason} -> ?H:throw_posix(Reason, <<"lstat">>, Cur)
    end;
resolve_symlink_segs(Cur, [Seg | Rest], Depth) ->
    Next = case Cur of
        <<"/">> -> <<"/", Seg/binary>>;
        _ -> <<Cur/binary, "/", Seg/binary>>
    end,
    NextStr = to_path_str(Next),
    case file:read_link_info(NextStr) of
        {ok, #file_info{type = symlink}} ->
            case file:read_link(NextStr) of
                {ok, TargetStr} ->
                    TargetBin = unicode:characters_to_binary(TargetStr, utf8),
                    Expanded = case TargetBin of
                        <<"/", _/binary>> -> TargetBin;
                        _ -> ?PATH:posix_join([Cur, TargetBin])
                    end,
                    Combined = case Rest of
                        [] -> ?PATH:posix_normalize(Expanded);
                        _ -> ?PATH:posix_normalize(iolist_to_binary([Expanded, <<"/">>, lists:join(<<"/">>, Rest)]))
                    end,
                    resolve_symlinks(Combined, Depth - 1);
                {error, Reason} ->
                    ?H:throw_posix(Reason, <<"readlink">>, Next)
            end;
        {ok, _} ->
            resolve_symlink_segs(Next, Rest, Depth);
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"lstat">>, Next)
    end.

do_readlink(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    case file:read_link(to_path_str(PathBin)) of
        {ok, Target} ->
            Bin = unicode:characters_to_binary(Target, utf8),
            format_name_enc(Bin, opt_encoding(Opts));
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"readlink">>, PathBin)
    end.

do_symlink(TargetVal, PathVal) ->
    TargetBin = to_path_bin(TargetVal),
    PathBin = to_path_bin(PathVal),
    case file:make_symlink(to_path_str(TargetBin), to_path_str(PathBin)) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"symlink">>, PathBin)
    end.

do_link(ExistingVal, NewVal) ->
    ExistingBin = to_path_bin(ExistingVal),
    NewBin = to_path_bin(NewVal),
    case file:make_link(to_path_str(ExistingBin), to_path_str(NewBin)) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"link">>, NewBin)
    end.

do_mkdtemp(PrefixVal, Opts) ->
    PrefixBin = to_path_bin(PrefixVal),
    Enc = opt_encoding(Opts),
    Created = mkdtemp_try(PrefixBin, 32),
    format_name_enc(Created, Enc).

mkdtemp_try(PrefixBin, 0) ->
    ?H:throw_posix(eexist, <<"mkdtemp">>, PrefixBin);
mkdtemp_try(PrefixBin, Tries) ->
    Suffix = random_temp_suffix(6),
    CandBin = <<PrefixBin/binary, Suffix/binary>>,
    case file:make_dir(to_path_str(CandBin)) of
        ok -> CandBin;
        {error, eexist} -> mkdtemp_try(PrefixBin, Tries - 1);
        {error, Reason} -> ?H:throw_posix(Reason, <<"mkdtemp">>, CandBin)
    end.

random_temp_suffix(N) ->
    Chars = <<"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789">>,
    Bytes = crypto:strong_rand_bytes(N),
    <<<<(binary:at(Chars, B rem byte_size(Chars))):8>> || <<B:8>> <= Bytes>>.

do_access(PathVal, ModeVal) ->
    PathBin = to_path_bin(PathVal),
    Mode = ?H:to_int(ModeVal, ?F_OK),
    case file:read_file_info(to_path_str(PathBin)) of
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"access">>, PathBin);
        {ok, #file_info{access = Access, mode = FileMode}} ->
            NeedR = (Mode band ?R_OK) =/= 0,
            NeedW = (Mode band ?W_OK) =/= 0,
            NeedX = (Mode band ?X_OK) =/= 0,
            HasR = (Access =:= read orelse Access =:= read_write),
            HasW = (Access =:= write orelse Access =:= read_write),
            HasX = (FileMode band 8#111) =/= 0,
            case (NeedR andalso not HasR) orelse (NeedW andalso not HasW) orelse (NeedX andalso not HasX) of
                true -> ?H:throw_posix(eacces, <<"access">>, PathBin);
                false -> undefined
            end
    end.

do_truncate(PathVal, LenVal) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Len = max(0, ?H:to_int(LenVal, 0)),
    case file:open(PathStr, [read, write, raw, binary]) of
        {ok, Io} ->
            Res = truncate_io(Io, Len),
            _ = file:close(Io),
            case Res of
                ok -> undefined;
                {error, Reason} -> ?H:throw_posix(Reason, <<"ftruncate">>, PathBin)
            end;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"open">>, PathBin)
    end.

truncate_io(Io, Len) ->
    case file:position(Io, eof) of
        {ok, CurSize} when Len > CurSize ->
            Pad = binary:copy(<<0>>, Len - CurSize),
            file:write(Io, Pad);
        {ok, _} ->
            case file:position(Io, Len) of
                {ok, _} -> file:truncate(Io);
                Err -> Err
            end;
        Err -> Err
    end.

%%====================================================================
%% Low-Level File Descriptor Operations
%%====================================================================

do_open(PathVal, FlagsVal, ModeVal) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Modes = flag_to_file_modes(FlagsVal, read),
    case file:open(PathStr, [raw, binary | Modes]) of
        {ok, Io} ->
            case lists:member(write, Modes) orelse lists:member(append, Modes) of
                true ->
                    case ?H:is_nullish(ModeVal) of
                        false -> _ = file:change_mode(PathStr, parse_mode(ModeVal));
                        true -> ok
                    end;
                false -> ok
            end,
            Fd = erlang:unique_integer([positive]) + 10,
            ?H:state_put({fs_fd, Fd}, #{io => Io, path => PathBin, path_str => PathStr}),
            Fd;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"open">>, PathBin)
    end.

get_fd_entry(FdVal, Syscall) ->
    Fd = ?H:to_int(FdVal, -1),
    case ?H:state_get({fs_fd, Fd}) of
        undefined -> ?H:throw_posix(ebadf, Syscall, undefined);
        Entry -> {Fd, Entry}
    end.

do_read_fd(FdVal, BufVal, RestArgs) ->
    {_Fd, #{io := Io}} = get_fd_entry(FdVal, <<"read">>),
    BufBytes = ?BUF:get_bytes(BufVal),
    BufLen = byte_size(BufBytes),
    {Offset, Length, Position} = parse_read_fd_args(RestArgs, BufLen),
    ReadRes = case Position of
        P when is_integer(P), P >= 0 ->
            file:pread(Io, P, Length);
        _ ->
            file:read(Io, Length)
    end,
    case ReadRes of
        eof ->
            0;
        {ok, Chunk} ->
            N = byte_size(Chunk),
            NewBytes = patch_binary(BufBytes, Offset, Chunk),
            ?BUF:set_bytes(BufVal, NewBytes),
            N;
        {error, Reason} ->
            ?H:throw_posix(Reason, <<"read">>, undefined)
    end.

parse_read_fd_args([Opts], BufLen) when element(1, Opts) =:= ts_obj ->
    Off = max(0, ?H:to_int(?H:get(Opts, <<"offset">>), 0)),
    Len = max(0, min(BufLen - Off, ?H:to_int(?H:get(Opts, <<"length">>), BufLen - Off))),
    Pos = case ?H:get(Opts, <<"position">>) of
        P when is_integer(P) -> P;
        P when is_float(P) -> trunc(P);
        _ -> null
    end,
    {Off, Len, Pos};
parse_read_fd_args(Args, BufLen) ->
    Off = max(0, ?H:to_int(?H:arg(Args, 0, 0), 0)),
    Len = max(0, min(BufLen - Off, ?H:to_int(?H:arg(Args, 1, BufLen - Off), BufLen - Off))),
    PosArg = ?H:arg(Args, 2, null),
    Pos = case PosArg of
        P when is_integer(P) -> P;
        P when is_float(P) -> trunc(P);
        _ -> null
    end,
    {Off, Len, Pos}.

patch_binary(Orig, Offset, Chunk) ->
    OrigLen = byte_size(Orig),
    ChunkLen = byte_size(Chunk),
    SafeOff = min(max(0, Offset), OrigLen),
    CopyLen = min(ChunkLen, OrigLen - SafeOff),
    <<Pre:SafeOff/binary, _:CopyLen/binary, Post/binary>> = Orig,
    <<Part:CopyLen/binary, _/binary>> = Chunk,
    <<Pre/binary, Part/binary, Post/binary>>.

do_write_fd(FdVal, DataVal, RestArgs) ->
    {_Fd, #{io := Io}} = get_fd_entry(FdVal, <<"write">>),
    {BytesToWrite, Position} = case is_binary(DataVal) of
        true ->
            %% writeSync(fd, string[, position[, encoding]])
            PosArg = ?H:arg(RestArgs, 0, null),
            EncArg = ?H:arg(RestArgs, 1, <<"utf8">>),
            Pos = case PosArg of
                P when is_integer(P) -> P;
                P when is_float(P) -> trunc(P);
                _ -> null
            end,
            Enc = case ?H:is_nullish(EncArg) of true -> <<"utf8">>; false -> ?H:to_bin(EncArg) end,
            {?H:encode_bytes(DataVal, Enc), Pos};
        false ->
            %% writeSync(fd, buffer[, offset[, length[, position]]])
            Full = ?BUF:get_bytes(DataVal),
            FullLen = byte_size(Full),
            Off = max(0, min(FullLen, ?H:to_int(?H:arg(RestArgs, 0, 0), 0))),
            Len = max(0, min(FullLen - Off, ?H:to_int(?H:arg(RestArgs, 1, FullLen - Off), FullLen - Off))),
            PosArg = ?H:arg(RestArgs, 2, null),
            Pos = case PosArg of
                P when is_integer(P) -> P;
                P when is_float(P) -> trunc(P);
                _ -> null
            end,
            {binary:part(Full, Off, Len), Pos}
    end,
    WriteRes = case Position of
        P2 when is_integer(P2), P2 >= 0 ->
            file:pwrite(Io, P2, BytesToWrite);
        _ ->
            file:write(Io, BytesToWrite)
    end,
    case WriteRes of
        ok -> byte_size(BytesToWrite);
        {error, Reason} -> ?H:throw_posix(Reason, <<"write">>, undefined)
    end.

do_fstat(FdVal) ->
    {_Fd, #{path_str := PathStr, path := PathBin}} = get_fd_entry(FdVal, <<"fstat">>),
    case file:read_file_info(PathStr, [{time, posix}]) of
        {ok, FI} -> make_stats(FI);
        {error, Reason} -> ?H:throw_posix(Reason, <<"fstat">>, PathBin)
    end.

do_fsync(FdVal) ->
    {_Fd, #{io := Io}} = get_fd_entry(FdVal, <<"fsync">>),
    case file:sync(Io) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"fsync">>, undefined)
    end.

do_ftruncate(FdVal, LenVal) ->
    {_Fd, #{io := Io}} = get_fd_entry(FdVal, <<"ftruncate">>),
    Len = max(0, ?H:to_int(LenVal, 0)),
    case truncate_io(Io, Len) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"ftruncate">>, undefined)
    end.

do_close(FdVal) ->
    {Fd, #{io := Io}} = get_fd_entry(FdVal, <<"close">>),
    ?H:state_del({fs_fd, Fd}),
    case file:close(Io) of
        ok -> undefined;
        {error, Reason} -> ?H:throw_posix(Reason, <<"close">>, undefined)
    end.

make_file_handle(Fd) ->
    ?H:new_obj([
        {<<"fd">>, Fd},
        {<<"read">>, ?H:fn(fun(_, A) ->
            Buf = ?H:arg(A, 0),
            Rest = lists:nthtail(min(1, length(A)), A),
            run_promise(fun() ->
                N = do_read_fd(Fd, Buf, Rest),
                ?H:new_obj([{<<"bytesRead">>, N}, {<<"buffer">>, Buf}])
            end)
        end, <<"read">>, 4)},
        {<<"write">>, ?H:fn(fun(_, A) ->
            Data = ?H:arg(A, 0),
            Rest = lists:nthtail(min(1, length(A)), A),
            run_promise(fun() ->
                N = do_write_fd(Fd, Data, Rest),
                ?H:new_obj([{<<"bytesWritten">>, N}, {<<"buffer">>, Data}])
            end)
        end, <<"write">>, 4)},
        {<<"readFile">>, ?H:fn(fun(_, A) ->
            Opts = ?H:arg(A, 0),
            run_promise(fun() ->
                {_Fd2, #{path := PathBin}} = get_fd_entry(Fd, <<"read">>),
                do_read_file(PathBin, Opts)
            end)
        end, <<"readFile">>, 1)},
        {<<"writeFile">>, ?H:fn(fun(_, A) ->
            Data = ?H:arg(A, 0),
            Opts = ?H:arg(A, 1),
            run_promise(fun() ->
                {_Fd2, #{path := PathBin}} = get_fd_entry(Fd, <<"write">>),
                do_write_file(PathBin, Data, Opts)
            end)
        end, <<"writeFile">>, 2)},
        {<<"stat">>, ?H:fn(fun(_, _) ->
            run_promise(fun() -> do_fstat(Fd) end)
        end, <<"stat">>, 0)},
        {<<"sync">>, ?H:fn(fun(_, _) ->
            run_promise(fun() -> do_fsync(Fd) end)
        end, <<"sync">>, 0)},
        {<<"truncate">>, ?H:fn(fun(_, A) ->
            Len = ?H:arg(A, 0, 0),
            run_promise(fun() -> do_ftruncate(Fd, Len) end)
        end, <<"truncate">>, 1)},
        {<<"close">>, ?H:fn(fun(_, _) ->
            run_promise(fun() -> do_close(Fd) end)
        end, <<"close">>, 0)}
    ]).

flag_to_file_modes(Flags, _Default) when is_integer(Flags) ->
    AccMode = Flags band 3,
    Base = case AccMode of
        ?O_WRONLY -> [write];
        ?O_RDWR -> [read, write];
        _ -> [read]
    end,
    M1 = case (Flags band ?O_APPEND) =/= 0 of
        true -> [append | lists:delete(write, Base)];
        false -> Base
    end,
    M2 = case (Flags band ?O_EXCL) =/= 0 of
        true -> [exclusive | M1];
        false -> M1
    end,
    M2;
flag_to_file_modes(FlagVal, Default) ->
    case ?H:is_nullish(FlagVal) of
        true -> [Default];
        false ->
            case ?H:to_bin(FlagVal) of
                <<"r">> -> [read];
                <<"rs">> -> [read];
                <<"sr">> -> [read];
                <<"r+">> -> [read, write];
                <<"rs+">> -> [read, write];
                <<"sr+">> -> [read, write];
                <<"w">> -> [write];
                <<"wx">> -> [write, exclusive];
                <<"xw">> -> [write, exclusive];
                <<"w+">> -> [read, write];
                <<"wx+">> -> [read, write, exclusive];
                <<"xw+">> -> [read, write, exclusive];
                <<"a">> -> [append];
                <<"ax">> -> [append, exclusive];
                <<"xa">> -> [append, exclusive];
                <<"a+">> -> [read, append];
                <<"ax+">> -> [read, append, exclusive];
                <<"xa+">> -> [read, append, exclusive];
                <<"as">> -> [append];
                <<"as+">> -> [read, append];
                _ -> [Default]
            end
    end.

%%====================================================================
%% Streams: createReadStream / createWriteStream
%%====================================================================

read_stream_ctor() ->
    case ?H:state_get(ctor_fs_read_stream) of
        undefined ->
            Ctor = ?H:ctor(<<"ReadStream">>, fun(_This, Args) ->
                do_create_read_stream(?H:arg(Args, 0), ?H:arg(Args, 1))
            end, ?ST:readable_ctor()),
            ?H:method(Ctor, <<"close">>, fun(This, Args) ->
                Cb = ?H:arg(Args, 0),
                ?H:call_method(This, <<"destroy">>, []),
                case ?H:is_callable(Cb) of
                    true -> ?H:next_tick(fun() -> ?H:call(Cb, This, []) end);
                    false -> ok
                end,
                undefined
            end),
            ?H:state_put(ctor_fs_read_stream, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

write_stream_ctor() ->
    case ?H:state_get(ctor_fs_write_stream) of
        undefined ->
            Ctor = ?H:ctor(<<"WriteStream">>, fun(_This, Args) ->
                do_create_write_stream(?H:arg(Args, 0), ?H:arg(Args, 1))
            end, ?ST:writable_ctor()),
            ?H:method(Ctor, <<"close">>, fun(This, Args) ->
                Cb = ?H:arg(Args, 0),
                ?H:call_method(This, <<"destroy">>, []),
                case ?H:is_callable(Cb) of
                    true -> ?H:next_tick(fun() -> ?H:call(Cb, This, []) end);
                    false -> ok
                end,
                undefined
            end),
            ?H:state_put(ctor_fs_write_stream, Ctor),
            Ctor;
        Cached ->
            Cached
    end.

stats_proto() ->
    case ?H:pt_get(proto_fs_stats) of
        undefined ->
            Ctor = stats_ctor(),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_fs_stats, Proto),
            Proto;
        Cached ->
            Cached
    end.

stats_ctor() ->
    case ?H:pt_get(ctor_fs_stats) of
        undefined ->
            Ctor = ?H:ctor(<<"Stats">>, fun(This, _Args) -> This end, undefined),
            ?H:method(Ctor, <<"isFile">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#100000
            end),
            ?H:method(Ctor, <<"isDirectory">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#040000
            end),
            ?H:method(Ctor, <<"isSymbolicLink">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#120000
            end),
            ?H:method(Ctor, <<"isFIFO">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#010000
            end),
            ?H:method(Ctor, <<"isSocket">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#140000
            end),
            ?H:method(Ctor, <<"isBlockDevice">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#060000
            end),
            ?H:method(Ctor, <<"isCharacterDevice">>, fun(This, _) ->
                (?H:to_int(?H:get(This, <<"mode">>), 0) band 8#170000) =:= 8#020000
            end),
            ?H:class_getter(Ctor, <<"atime">>, fun(This, _) -> make_js_date(?H:get(This, <<"atimeMs">>, 0)) end),
            ?H:class_getter(Ctor, <<"mtime">>, fun(This, _) -> make_js_date(?H:get(This, <<"mtimeMs">>, 0)) end),
            ?H:class_getter(Ctor, <<"ctime">>, fun(This, _) -> make_js_date(?H:get(This, <<"ctimeMs">>, 0)) end),
            ?H:class_getter(Ctor, <<"birthtime">>, fun(This, _) -> make_js_date(?H:get(This, <<"birthtimeMs">>, 0)) end),
            ?H:pt_put(proto_fs_stats, ?H:get(Ctor, <<"prototype">>)),
            ?H:pt_put(ctor_fs_stats, Ctor),
            Ctor;
        Cached -> Cached
    end.

dirent_ctor() ->
    case ?H:state_get(ctor_fs_dirent) of
        undefined ->
            Ctor = ?H:ctor(<<"Dirent">>, fun(This, _Args) -> This end, undefined),
            ?H:state_put(ctor_fs_dirent, Ctor),
            Ctor;
        Cached -> Cached
    end.

do_create_read_stream(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Enc = opt_encoding(Opts),
    Start = case ?H:is_nullish(Opts) orelse is_binary(Opts) of
        true -> 0;
        false -> max(0, ?H:to_int(?H:get(Opts, <<"start">>), 0))
    end,
    EndPos = case ?H:is_nullish(Opts) orelse is_binary(Opts) of
        true -> infinity;
        false ->
            case ?H:get(Opts, <<"end">>) of
                E when is_integer(E), E >= 0 -> E;
                E when is_float(E), E >= 0 -> trunc(E);
                _ -> infinity
            end
    end,
    HighWater = case ?H:is_nullish(Opts) orelse is_binary(Opts) of
        true -> 65536;
        false -> max(1, ?H:to_int(?H:get(Opts, <<"highWaterMark">>), 65536))
    end,
    StateRef = ?H:state_new(#{
        io => undefined,
        pos => Start,
        end_pos => EndPos,
        hwm => HighWater,
        bytes_read => 0,
        done => false
    }),
    Stream = ?ST:new_readable(#{
        read => fun(Self) ->
            read_stream_pump(Self, PathBin, PathStr, StateRef)
        end
    }),
    RSProto = ?H:get(read_stream_ctor(), <<"prototype">>),
    case ?H:is_nullish(RSProto) of
        false -> sunbeam_js:set_proto(Stream, RSProto);
        true -> ok
    end,
    ?H:set(Stream, <<"path">>, PathBin),
    ?H:set(Stream, <<"bytesRead">>, 0),
    case Enc of
        undefined -> ok;
        _ -> ?H:call_method(Stream, <<"setEncoding">>, [Enc])
    end,
    Stream.

read_stream_pump(Self, PathBin, PathStr, StateRef) ->
    St = ?H:state_get(StateRef),
    case maps:get(done, St, true) of
        true -> ok;
        false ->
            case ensure_read_io(Self, PathBin, PathStr, StateRef, St) of
                error -> ok;
                {ok, St1 = #{io := Io, pos := Pos, end_pos := EndPos, hwm := Hwm, bytes_read := BytesRead}} ->
                    ToRead = case EndPos of
                        infinity -> Hwm;
                        _ -> min(Hwm, EndPos - Pos + 1)
                    end,
                    case ToRead =< 0 of
                        true ->
                            close_read_stream(Self, StateRef, St1, Io);
                        false ->
                            case file:read(Io, ToRead) of
                                eof ->
                                    close_read_stream(Self, StateRef, St1, Io);
                                {ok, Chunk} ->
                                    Len = byte_size(Chunk),
                                    NewBytes = BytesRead + Len,
                                    ?H:state_put(StateRef, St1#{pos => Pos + Len, bytes_read => NewBytes}),
                                    ?H:set(Self, <<"bytesRead">>, NewBytes),
                                    ?H:call_method(Self, <<"push">>, [?H:from_bytes(Chunk)]);
                                {error, Reason} ->
                                    _ = file:close(Io),
                                    ?H:state_put(StateRef, St1#{io => undefined, done => true}),
                                    Err = make_posix_err(Reason, <<"read">>, PathBin),
                                    ?EV:emit(Self, <<"error">>, [Err]),
                                    ?EV:emit(Self, <<"close">>, [])
                            end
                    end
            end
    end.

ensure_read_io(_Self, _PathBin, _PathStr, _StateRef, St = #{io := Io}) when Io =/= undefined ->
    {ok, St};
ensure_read_io(Self, PathBin, PathStr, StateRef, St = #{pos := Start}) ->
    case file:open(PathStr, [read, raw, binary]) of
        {ok, Io} ->
            case Start > 0 of
                true -> _ = file:position(Io, Start);
                false -> ok
            end,
            St1 = St#{io => Io},
            ?H:state_put(StateRef, St1),
            ?EV:emit(Self, <<"open">>, [0]),
            ?EV:emit(Self, <<"ready">>, []),
            {ok, St1};
        {error, Reason} ->
            ?H:state_put(StateRef, St#{done => true}),
            Err = make_posix_err(Reason, <<"open">>, PathBin),
            ?EV:emit(Self, <<"error">>, [Err]),
            ?EV:emit(Self, <<"close">>, []),
            error
    end.

close_read_stream(Self, StateRef, St, Io) ->
    _ = file:close(Io),
    ?H:state_put(StateRef, St#{io => undefined, done => true}),
    ?H:call_method(Self, <<"push">>, [null]),
    ?EV:emit(Self, <<"close">>, []).

do_create_write_stream(PathVal, Opts) ->
    PathBin = to_path_bin(PathVal),
    PathStr = to_path_str(PathBin),
    Flag = case ?H:is_nullish(Opts) orelse is_binary(Opts) of
        true -> <<"w">>;
        false -> ?H:get(Opts, <<"flags">>, <<"w">>)
    end,
    Modes = flag_to_file_modes(Flag, write),
    StateRef = ?H:state_new(#{io => undefined, bytes_written => 0, closed => false, stream => undefined}),
    Stream = ?ST:new_writable(#{
        write => fun(Chunk, Enc, DoneCb) ->
            Bytes = ?H:to_bytes(Chunk, Enc),
            St = ?H:state_get(StateRef),
            case ensure_write_io(PathBin, PathStr, Modes, StateRef, St) of
                {error, Err} ->
                    ?H:call(DoneCb, undefined, [Err]);
                {ok, St1 = #{io := Io, bytes_written := BW, stream := SObj}} ->
                    case file:write(Io, Bytes) of
                        ok ->
                            NewBW = BW + byte_size(Bytes),
                            ?H:state_put(StateRef, St1#{bytes_written => NewBW}),
                            case SObj of
                                undefined -> ok;
                                _ -> ?H:set(SObj, <<"bytesWritten">>, NewBW)
                            end,
                            ?H:call(DoneCb, undefined, []);
                        {error, Reason} ->
                            Err = make_posix_err(Reason, <<"write">>, PathBin),
                            ?H:call(DoneCb, undefined, [Err])
                    end
            end
        end,
        final => fun(DoneCb) ->
            St = ?H:state_get(StateRef),
            case ensure_write_io(PathBin, PathStr, Modes, StateRef, St) of
                {error, Err} ->
                    ?H:call(DoneCb, undefined, [Err]);
                {ok, St1 = #{io := Io, stream := SObj}} ->
                    _ = file:close(Io),
                    ?H:state_put(StateRef, St1#{io => undefined, closed => true}),
                    ?H:call(DoneCb, undefined, []),
                    case SObj of
                        undefined -> ok;
                        _ -> ?EV:emit(SObj, <<"close">>, [])
                    end
            end
        end
    }),
    St0 = ?H:state_get(StateRef),
    ?H:state_put(StateRef, St0#{stream => Stream}),
    WSProto = ?H:get(write_stream_ctor(), <<"prototype">>),
    case ?H:is_nullish(WSProto) of
        false -> sunbeam_js:set_proto(Stream, WSProto);
        true -> ok
    end,
    ?H:set(Stream, <<"path">>, PathBin),
    ?H:set(Stream, <<"bytesWritten">>, 0),
    Stream.

ensure_write_io(_PathBin, _PathStr, _Modes, _StateRef, St = #{io := Io}) when Io =/= undefined ->
    {ok, St};
ensure_write_io(PathBin, PathStr, Modes, StateRef, St) ->
    case file:open(PathStr, [raw, binary | Modes]) of
        {ok, Io} ->
            St1 = St#{io => Io},
            ?H:state_put(StateRef, St1),
            case maps:get(stream, St1, undefined) of
                undefined -> ok;
                SObj ->
                    ?EV:emit(SObj, <<"open">>, [0]),
                    ?EV:emit(SObj, <<"ready">>, [])
            end,
            {ok, St1};
        {error, Reason} ->
            {error, make_posix_err(Reason, <<"open">>, PathBin)}
    end.

make_posix_err(Reason, SyscallBin, PathBin) ->
    ?H:make_sys_error(?H:posix_code(Reason), SyscallBin, PathBin, ?H:posix_message(Reason)).

%%====================================================================
%% File Watchers: watch / watchFile / unwatchFile
%%====================================================================

do_watch(FilenameVal, OptsOrListener, MaybeListener) ->
    PathBin = to_path_bin(FilenameVal),
    PathStr = to_path_str(PathBin),
    {Opts, Listener} = case ?H:is_callable(OptsOrListener) of
        true -> {undefined, OptsOrListener};
        false -> {OptsOrListener, MaybeListener}
    end,
    Persistent = opt_bool(Opts, <<"persistent">>, true),
    Watcher = ?H:new_obj(),
    ?EV:attach_emitter_methods(Watcher),
    case ?H:is_callable(Listener) of
        true -> ?EV:add_listener(Watcher, <<"change">>, Listener);
        false -> ok
    end,
    Ref = erlang:unique_integer([positive]),
    case Persistent of
        true -> ?H:event_loop_ref(Ref);
        false -> ok
    end,
    BaseName = ?PATH:posix_basename(PathBin),
    InitSnap = take_watch_snapshot(PathStr),
    sunbeam_rt:escape_req_arena(),
    Pid = spawn(fun() ->
        watch_loop(Watcher, PathStr, BaseName, InitSnap, 150)
    end),
    StateRef = ?H:state_new(#{pid => Pid, ref => Ref, refed => Persistent, closed => false}),
    ?H:set(Watcher, <<"close">>, ?H:fn(fun(This, _) ->
        St = ?H:state_get(StateRef),
        case maps:get(closed, St, true) of
            true -> undefined;
            false ->
                maps:get(pid, St) ! stop,
                case maps:get(refed, St, false) of
                    true -> ?H:event_loop_unref(maps:get(ref, St));
                    false -> ok
                end,
                ?H:state_put(StateRef, St#{closed => true, refed => false}),
                ?EV:emit(This, <<"close">>, []),
                undefined
        end
    end, <<"close">>, 0)),
    ?H:set(Watcher, <<"ref">>, ?H:fn(fun(This, _) ->
        St = ?H:state_get(StateRef),
        case maps:get(closed, St, true) orelse maps:get(refed, St, false) of
            true -> This;
            false ->
                ?H:event_loop_ref(maps:get(ref, St)),
                ?H:state_put(StateRef, St#{refed => true}),
                This
        end
    end, <<"ref">>, 0)),
    ?H:set(Watcher, <<"unref">>, ?H:fn(fun(This, _) ->
        St = ?H:state_get(StateRef),
        case maps:get(refed, St, false) of
            false -> This;
            true ->
                ?H:event_loop_unref(maps:get(ref, St)),
                ?H:state_put(StateRef, St#{refed => false}),
                This
        end
    end, <<"unref">>, 0)),
    Watcher.

watch_loop(Watcher, PathStr, BaseName, PrevSnap, IntervalMs) ->
    receive
        stop -> ok
    after IntervalMs ->
        NewSnap = take_watch_snapshot(PathStr),
        case NewSnap =:= PrevSnap of
            true ->
                watch_loop(Watcher, PathStr, BaseName, PrevSnap, IntervalMs);
            false ->
                {EvType, ChangedName} = diff_watch_snapshot(PrevSnap, NewSnap, BaseName),
                ?H:post_callback(fun() ->
                    ?EV:emit(Watcher, <<"change">>, [EvType, ChangedName])
                end),
                watch_loop(Watcher, PathStr, BaseName, NewSnap, IntervalMs)
        end
    end.

take_watch_snapshot(PathStr) ->
    case file:read_file_info(PathStr, [{time, posix}]) of
        {ok, #file_info{type = directory, mtime = Mtime}} ->
            Entries = case file:list_dir(PathStr) of
                {ok, L} -> lists:sort(L);
                _ -> []
            end,
            {dir, Mtime, Entries};
        {ok, #file_info{size = Size, mtime = Mtime}} ->
            {file, Size, Mtime};
        {error, _} ->
            missing
    end.

diff_watch_snapshot({dir, _, OldList}, {dir, _, NewList}, BaseName) ->
    Added = NewList -- OldList,
    Removed = OldList -- NewList,
    case Added ++ Removed of
        [First | _] -> {<<"rename">>, unicode:characters_to_binary(First, utf8)};
        [] -> {<<"change">>, BaseName}
    end;
diff_watch_snapshot(missing, _, BaseName) -> {<<"rename">>, BaseName};
diff_watch_snapshot(_, missing, BaseName) -> {<<"rename">>, BaseName};
diff_watch_snapshot(_, _, BaseName) -> {<<"change">>, BaseName}.

do_watch_file(FilenameVal, OptsOrListener, MaybeListener) ->
    PathBin = to_path_bin(FilenameVal),
    PathStr = to_path_str(PathBin),
    {Opts, Listener} = case ?H:is_callable(OptsOrListener) of
        true -> {undefined, OptsOrListener};
        false -> {OptsOrListener, MaybeListener}
    end,
    Interval = case ?H:is_nullish(Opts) of
        true -> 5007;
        false -> max(50, ?H:to_int(?H:get(Opts, <<"interval">>), 5007))
    end,
    Persistent = opt_bool(Opts, <<"persistent">>, true),
    do_unwatch_file(PathBin, undefined),
    Ref = erlang:unique_integer([positive]),
    case Persistent of
        true -> ?H:event_loop_ref(Ref);
        false -> ok
    end,
    InitInfo = read_stat_or_zero(PathStr),
    sunbeam_rt:escape_req_arena(),
    Pid = spawn(fun() ->
        watch_file_loop(PathStr, InitInfo, Listener, Interval)
    end),
    ?H:state_put({watch_file, PathBin}, #{pid => Pid, ref => Ref, refed => Persistent}),
    undefined.

watch_file_loop(PathStr, PrevInfo, Listener, Interval) ->
    receive
        stop -> ok
    after Interval ->
        CurrInfo = read_stat_or_zero(PathStr),
        case CurrInfo =:= PrevInfo of
            true ->
                watch_file_loop(PathStr, PrevInfo, Listener, Interval);
            false ->
                case ?H:is_callable(Listener) of
                    true ->
                        ?H:post_callback(fun() ->
                            ?H:call(Listener, undefined, [make_stats(CurrInfo), make_stats(PrevInfo)])
                        end);
                    false -> ok
                end,
                watch_file_loop(PathStr, CurrInfo, Listener, Interval)
        end
    end.

read_stat_or_zero(PathStr) ->
    case file:read_file_info(PathStr, [{time, posix}]) of
        {ok, FI} -> FI;
        _ -> #file_info{
            size = 0, type = other, access = none, mode = 0,
            atime = 0, mtime = 0, ctime = 0, uid = 0, gid = 0,
            inode = 0, links = 0, major_device = 0, minor_device = 0
        }
    end.

do_unwatch_file(FilenameVal, _Listener) ->
    PathBin = to_path_bin(FilenameVal),
    case ?H:state_get({watch_file, PathBin}) of
        undefined -> ok;
        #{pid := Pid, ref := Ref, refed := Refed} ->
            Pid ! stop,
            case Refed of
                true -> ?H:event_loop_unref(Ref);
                false -> ok
            end,
            ?H:state_del({watch_file, PathBin})
    end,
    undefined.

%%====================================================================
%% Constants
%%====================================================================

build_constants() ->
    case ?H:state_get(mod_fs_constants) of
        undefined ->
            Consts = ?H:new_obj([
                {<<"F_OK">>, ?F_OK},
                {<<"R_OK">>, ?R_OK},
                {<<"W_OK">>, ?W_OK},
                {<<"X_OK">>, ?X_OK},
                {<<"O_RDONLY">>, ?O_RDONLY},
                {<<"O_WRONLY">>, ?O_WRONLY},
                {<<"O_RDWR">>, ?O_RDWR},
                {<<"O_CREAT">>, ?O_CREAT},
                {<<"O_EXCL">>, ?O_EXCL},
                {<<"O_NOCTTY">>, ?O_NOCTTY},
                {<<"O_TRUNC">>, ?O_TRUNC},
                {<<"O_APPEND">>, ?O_APPEND},
                {<<"O_DIRECTORY">>, ?O_DIRECTORY},
                {<<"O_NOFOLLOW">>, ?O_NOFOLLOW},
                {<<"O_SYNC">>, ?O_SYNC},
                {<<"COPYFILE_EXCL">>, ?COPYFILE_EXCL},
                {<<"COPYFILE_FICLONE">>, ?COPYFILE_FICLONE},
                {<<"COPYFILE_FICLONE_FORCE">>, ?COPYFILE_FICLONE_FORCE},
                {<<"S_IFMT">>, 8#170000},
                {<<"S_IFREG">>, 8#100000},
                {<<"S_IFDIR">>, 8#040000},
                {<<"S_IFCHR">>, 8#020000},
                {<<"S_IFBLK">>, 8#060000},
                {<<"S_IFIFO">>, 8#010000},
                {<<"S_IFLNK">>, 8#120000},
                {<<"S_IFSOCK">>, 8#140000}
            ]),
            ?H:state_put(mod_fs_constants, Consts),
            Consts;
        Cached ->
            Cached
    end.
