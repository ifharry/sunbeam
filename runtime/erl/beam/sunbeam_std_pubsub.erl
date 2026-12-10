%%%-------------------------------------------------------------------
%%% @doc Cluster-wide Phoenix.PubSub-style topic pubsub (`sunbeam/pubsub`),
%%% backed by OTP `pg` process groups with automatic cross-node disterl
%%% marshaling and zero-copy local delivery.
%%%-------------------------------------------------------------------
-module(sunbeam_std_pubsub).

-export([
    exports/0,
    module_exports/0
]).

-define(H, sunbeam_std_helpers).

module_exports() ->
    PS = exports(),
    ?H:wrap_module_default([{<<"PubSub">>, PS}], PS).

exports() ->
    Obj = sunbeam_js:new_object(),
    ?H:add_fn(Obj, <<"subscribe">>, 1, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Pid = resolve_sub_pid(sunbeam_rt:arg_at(Args, 1)),
        GroupKey = {sunbeam_pubsub, Topic},
        ok = pg:join(GroupKey, Pid),
        ?H:make_fn(fun(_, _) ->
            _ = pg:leave(GroupKey, Pid),
            undefined
        end, <<"unsubscribe">>, 0)
    end),
    ?H:add_fn(Obj, <<"unsubscribe">>, 1, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Pid = resolve_sub_pid(sunbeam_rt:arg_at(Args, 1)),
        _ = pg:leave({sunbeam_pubsub, Topic}, Pid),
        undefined
    end),
    ?H:add_fn(Obj, <<"broadcast">>, 2, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        Msg = sunbeam_rt:arg_at(Args, 1),
        deliver(pg:get_members({sunbeam_pubsub, Topic}), undefined, Msg),
        undefined
    end),
    ?H:add_fn(Obj, <<"broadcastFrom">>, 3, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        FromPid = resolve_sub_pid(sunbeam_rt:arg_at(Args, 0)),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 1)),
        Msg = sunbeam_rt:arg_at(Args, 2),
        deliver(pg:get_members({sunbeam_pubsub, Topic}), FromPid, Msg),
        undefined
    end),
    ?H:add_fn(Obj, <<"subscribers">>, 1, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        sunbeam_js:new_array(pg:get_members({sunbeam_pubsub, Topic}))
    end),
    ?H:add_fn(Obj, <<"localSubscribers">>, 1, fun(_, Args) ->
        sunbeam_std_cluster:ensure_pg_started(),
        Topic = ?H:to_bin(sunbeam_rt:arg_at(Args, 0)),
        sunbeam_js:new_array(pg:get_local_members({sunbeam_pubsub, Topic}))
    end),
    Obj.

resolve_sub_pid(undefined) -> self();
resolve_sub_pid(null) -> self();
resolve_sub_pid(Target) ->
    case ?H:resolve_pid(Target) of
        Pid when is_pid(Pid) -> Pid;
        _ -> ?H:throw_error(<<"TypeError">>, <<"PubSub requires a valid Pid or process ref">>)
    end.

deliver(Members, ExcludePid, Msg) ->
    SelfNode = node(),
    Filtered = case ExcludePid of
        undefined -> Members;
        _ -> [P || P <- Members, P =/= ExcludePid]
    end,
    WireMsg = case lists:any(fun(P) -> node(P) =/= SelfNode end, Filtered) of
        true -> ?H:to_wire(Msg);
        false -> undefined
    end,
    lists:foreach(
        fun(Pid) ->
            case node(Pid) =:= SelfNode of
                true -> Pid ! {sunbeam_local, Msg};
                false -> Pid ! {sunbeam_wire, WireMsg}
            end
        end,
        Filtered
    ).
