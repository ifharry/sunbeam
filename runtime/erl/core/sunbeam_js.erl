%%%-------------------------------------------------------------------
%%% @doc Complete JavaScript semantics, object/array model, operators,
%%% coercions, classes, private fields, and iteration for sunbeam.
%%%-------------------------------------------------------------------
-module(sunbeam_js).

%% Compile-time ref boundary matching sunbeam_rt: startup refs < 2^40, post-init refs >= 2^40.
-define(POST_INIT_REF_BASE, 1099511627776).

%% Construction
-export([
    new_object/0,
    new_object/1,
    new_object_with_proto/1,
    new_object_from_map/2,
    new_array/0,
    new_array/1,
    new_array_rev/2,
    new_match_array/4,
    new_regexp/2,
    new_bigint/1,
    json_parse/1
]).

%% Object / Array / Spread / Destructuring helpers
-export([
    define_getter/3,
    define_setter/3,
    define_property/3,
    get_own_property_descriptor/2,
    array_push/2,
    array_push_len/2,
    array_push_many/2,
    array_pop/1,
    array_replace_elems/2,
    array_push_spread/2,
    array_push_hole/1,
    array_to_list/1,
    array_len/1,
    object_assign_spread/2,
    object_rest/2,
    array_rest/2,
    spread_args/1
]).

%% Properties, prototypes, freeze/seal & Private fields
-export([
    get_prop/2,
    get_prop_with_receiver/3,
    set_prop/3,
    set_prop_with_receiver/4,
    set_props_fast/2,
    del_prop/2,
    has_prop/2,
    has_own_prop/2,
    get_proto/1,
    set_proto/2,
    own_keys/1,
    own_string_keys/1,
    own_enumerable_keys/1,
    own_symbol_keys/1,
    freeze/1,
    seal/1,
    prevent_extensions/1,
    is_frozen/1,
    is_sealed/1,
    is_extensible/1,
    get_private/3,
    set_private/4,
    init_private/4
]).

%% Classes
-export([
    create_class/3,
    create_ctor/3,
    define_method/4,
    define_accessor/5
]).

%% Operators & Coercions
-export([
    add/2,
    sub/2,
    mul/2,
    div_op/2,
    rem_op/2,
    pow/2,
    bit_and/2,
    bit_or/2,
    bit_xor/2,
    bit_not/1,
    shl/2,
    shr/2,
    ushr/2,
    neg/1,
    pos/1,
    log_not/1,
    eq/2,
    neq/2,
    strict_eq/2,
    strict_neq/2,
    same_value/2,
    same_value_zero/2,
    lt/2,
    lte/2,
    gt/2,
    gte/2,
    typeof/1,
    instanceof/2,
    to_bool/1,
    to_number/1,
    to_number_raw/1,
    to_int32/1,
    to_uint32/1,
    to_string/1,
    to_prop_key/1,
    to_primitive/2,
    is_nullish/1,
    is_object_like/1,
    format_number/1,
    parse_number_str/1,
    concat_wtf8/2,
    concat_template/1,
    tagged_template/5
]).

%% Iteration
-export([
    for_in_keys/1,
    get_iterator/1,
    iter_next/1,
    iter_next_with_arg/2,
    iter_close/1,
    get_async_iterator/1,
    async_iter_next/1,
    iter_take_rest/1,
    make_array_like_iterator/1
]).

%% Low-level heap helpers
-export([
    alloc_ref/0,
    get_heap/1,
    get_heap_raw/1,
    get_heap_for_write/1,
    put_heap/2,
    put_heap_noscan/2,
    put_heap_new/2,
    mark_watched/1,
    invalidate_proto_cache/1,
    is_array_index/1,
    string_utf16_len/1,
    str_len/1,
    is_ascii/1,
    get_regexp_last_index/1,
    set_regexp_last_index/2,
    arr_len_lookup/1,
    arr_elems_lookup/2,
    entry_order/1,
    promote_split_props_on_read/2,
    commit_overlay_prop/3,
    lookup_proto_slot/3,
    js_obj_to_desc_map_fast/1
]).

%%====================================================================
%% Low-level Heap Helpers
%%====================================================================

alloc_ref() ->
    case erlang:get(sunbeam_init_phase) of
        true ->
            erlang:unique_integer([positive, monotonic]);
        _ ->
            case erlang:get(sunbeam_arena_active) of
                undefined ->
                    erlang:unique_integer([positive, monotonic]) + persistent_term:get(sunbeam_ref_base, 0);
                Tab ->
                    Id = erlang:get(sunbeam_arena_seq) + 1,
                    erlang:put(sunbeam_arena_seq, Id),
                    {lref, Tab, Id}
            end
    end.

const_or_pt_ro(Ref) ->
    case sunbeam_const:ro(Ref) of
        undefined -> persistent_term:get({sunbeam_ro, Ref}, undefined);
        Hit -> Hit
    end.

const_or_pt_ra(Ref) ->
    case sunbeam_const:ra(Ref) of
        undefined -> persistent_term:get({sunbeam_ra, Ref}, undefined);
        Hit -> Hit
    end.

const_or_pt_pc(Ref) ->
    case sunbeam_const:pc(Ref) of
        undefined -> persistent_term:get({sunbeam_pc, Ref}, undefined);
        Hit -> Hit
    end.

%% External ABI-compatible heap lookup: normalizes reversed `rorder` to forward `order`
%% so external callers (e.g. sunbeam_node_helpers:set_props, sunbeam_node_querystring)
%% always see `order` in JS insertion order. Core & hot callers that do not read `order`
%% (or call entry_order/1) use get_heap_raw/1 with zero list reversal.
get_heap(Ref) ->
    case get_heap_raw(Ref) of
        #{rorder := RevOrder} = Entry ->
            maps:remove(rorder, Entry#{order => lists:reverse(RevOrder)});
        Entry ->
            Entry
    end.

%% External fast heap lookup (keeps `rorder`, zero list reversal).
%% Strips `split_props` -> `resync_split` after hydration so external read-modify-write
%% callers (e.g. sunbeam_node_helpers:set_props) never fall back to prototype setters,
%% and put_heap/2 automatically resyncs updated values back into sunbeam_props.
get_heap_raw(Ref) ->
    case get_heap_internal(Ref) of
        #{split_props := true} = Entry ->
            maps:remove(split_props, Entry#{resync_split => true});
        Entry ->
            Entry
    end.

get_heap_internal({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _Len, _Flags, _Map} ->
                    #{
                        type => arr,
                        props => #{},
                        rorder => [],
                        proto => default_proto(array),
                        extensible => true
                    };
                {arr_slow, _Len, _Flags, _Map, Entry} ->
                    Entry;
                undefined ->
                    undefined;
                {fn_lite, Kind, CallSpec, Name, Arity} ->
                    materialize_fn_entry(Kind, CallSpec, Name, Arity);
                Entry ->
                    Entry
            end;
        _ ->
            case ets:lookup(sunbeam_rt:real_arena_tab(Tab), Id) of
                [{Id, Entry}] -> Entry;
                [{Id, fn_lite, Kind, CallSpec, Name, Arity}] ->
                    materialize_fn_entry(Kind, CallSpec, Name, Arity);
                [] ->
                    case ets:member(sunbeam_rt:real_arena_tab(Tab), {al, Id}) of
                        true ->
                            #{
                                type => arr,
                                props => #{},
                                rorder => [],
                                proto => default_proto(array),
                                extensible => true
                            };
                        false ->
                            undefined
                    end
            end
    end;
get_heap_internal(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    Entry = case const_or_pt_ro(Ref) of
        {ro, E} ->
            E;
        {static, _Flat, E} ->
            E;
        {fn_lite, Kind, CallSpec, Name, Arity} ->
            E = materialize_fn_entry(Kind, CallSpec, Name, Arity),
            E#{watched => true};
        undefined ->
            get_heap_ets(Ref)
    end,
    case erlang:get(sunbeam_overlay) of
        undefined -> Entry;
        _ -> sunbeam_rt:overlay_patch_entry(Ref, Entry)
    end;
get_heap_internal(Ref) ->
    Entry = get_heap_ets(Ref),
    case erlang:get(sunbeam_overlay) of
        undefined -> Entry;
        _ -> sunbeam_rt:overlay_patch_entry(Ref, Entry)
    end.

get_heap_ets(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{split_props := true} = Entry}] ->
            hydrate_split_props(Ref, Entry);
        [{Ref, Entry}] ->
            case Entry of
                #{mutable := true} -> ok;
                #{ro_promoted := true} -> ok;
                _ when Ref < ?POST_INIT_REF_BASE -> sunbeam_rt:promote_ro_obj(Ref, Entry);
                _ -> ok
            end,
            Entry;
        [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] ->
            if Ref < ?POST_INIT_REF_BASE ->
                   sunbeam_rt:promote_ro_fn_lite(Ref, Kind, CallSpec, Name, Arity);
               true -> ok
            end,
            materialize_fn_entry(Kind, CallSpec, Name, Arity);
        [] ->
            case ets:member(sunbeam_arr_len, Ref) of
                true ->
                    #{
                        type => arr,
                        props => #{},
                        rorder => [],
                        proto => default_proto(array),
                        extensible => true
                    };
                false ->
                    undefined
            end
    end.

%% Read heap entry for an upcoming write/mutation without triggering RO promotion
%% (avoids promoting an object or fn_lite into persistent_term only to immediately erase it!).
get_heap_for_write({lref, _, _} = Ref) ->
    get_heap_internal(Ref);
get_heap_for_write(Ref) ->
    Entry = get_heap_ets_nopromote(Ref),
    case erlang:get(sunbeam_overlay) of
        undefined -> Entry;
        _ -> sunbeam_rt:overlay_patch_entry(Ref, Entry)
    end.

get_heap_ets_nopromote(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{split_props := true} = Entry}] ->
            hydrate_split_props(Ref, Entry);
        [{Ref, Entry}] ->
            Entry;
        [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] ->
            E = materialize_fn_entry(Kind, CallSpec, Name, Arity),
            case is_integer(Ref) andalso Ref < ?POST_INIT_REF_BASE
                 andalso ets:member(sunbeam_promoted_refs, {ro_obj, Ref}) of
                true -> E#{watched => true};
                false -> E
            end;
        [] ->
            case ets:member(sunbeam_arr_len, Ref) of
                true ->
                    #{
                        type => arr,
                        props => #{},
                        rorder => [],
                        proto => default_proto(array),
                        extensible => true
                    };
                false ->
                    undefined
            end
    end.

hydrate_split_props(Ref, #{props := Props} = Entry) ->
    Props1 = maps:map(
        fun
            (K, {v, _} = Old) ->
                case ets:lookup_element(sunbeam_props, {Ref, K}, 2, '$sunbeam_prop_miss') of
                    '$sunbeam_prop_miss' -> Old;
                    '$sunbeam_desc' -> Old;
                    {'$sunbeam_val_desc', _} -> Old;
                    Latest -> {v, Latest}
                end;
            (_K, Desc) ->
                Desc
        end,
        Props
    ),
    Entry#{props => Props1}.

split_prop_row_val({v, V}) -> V;
split_prop_row_val({desc, #{value := V} = DM}) ->
    case maps:is_key(get, DM) orelse maps:is_key(set, DM) of
        true -> '$sunbeam_desc';
        false -> {'$sunbeam_val_desc', V}
    end;
split_prop_row_val(_Desc) -> '$sunbeam_desc'.

promote_split_props(Ref, #{type := Type, props := Props, proto := Proto} = Entry)
  when is_integer(Ref), (Type =:= obj orelse Type =:= fn) ->
    case maps:is_key(split_props, Entry)
         orelse maps:is_key(watched, Entry)
         orelse maps:get(frozen, Entry, false)
         orelse maps:get(sealed, Entry, false)
         orelse (Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1)) of
        true ->
            Entry;
        false ->
            Rows = maps:fold(
                fun(K, Desc, Acc) -> [{{Ref, K}, split_prop_row_val(Desc)} | Acc] end,
                [{{Ref, '$proto'}, Proto}],
                Props
            ),
            ets:insert(sunbeam_props, Rows),
            Entry#{mutable => true, split_props => true}
    end;
promote_split_props(_Ref, Entry) ->
    Entry.

%% Linearizable read-triggered split into sunbeam_props for post-init objects/functions
%% (Ref >= ?POST_INIT_REF_BASE) and already-mutable pre-init objects/functions.
%% Atomically claims split_props via ets:select_replace, inserts keys with insert_new so concurrent
%% writers can never be overwritten, and publishes '$proto' only after a Dekker post-check.
promote_split_props_on_read(Ref, #{type := Type, props := Props, proto := Proto} = Entry)
  when is_integer(Ref), (Type =:= obj orelse Type =:= fn),
       (Ref >= ?POST_INIT_REF_BASE orelse is_map_key(mutable, Entry)),
       not is_map_key(split_props, Entry),
       not is_map_key(watched, Entry) ->
    case maps:get(frozen, Entry, false) orelse maps:get(sealed, Entry, false)
         orelse (Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1)) of
        true ->
            ok;
        false ->
            Claimed = Entry#{mutable => true, split_props => true},
            case ets:select_replace(sunbeam_heap, [{{Ref, Entry}, [], [{{Ref, {const, Claimed}}}]}]) of
                1 ->
                    maps:foreach(
                        fun(K, Desc) -> ets:insert_new(sunbeam_props, {{Ref, K}, split_prop_row_val(Desc)}) end,
                        Props
                    ),
                    case ets:lookup(sunbeam_heap, Ref) of
                        [{Ref, #{split_props := true, props := CurProps}}]
                          when map_size(CurProps) =:= map_size(Props) ->
                            ets:insert_new(sunbeam_props, {{Ref, '$proto'}, Proto}),
                            ok;
                        [{Ref, #{split_props := true, props := CurProps}}] ->
                            maps:foreach(
                                fun(K, _) ->
                                    case maps:is_key(K, CurProps) of
                                        true -> ok;
                                        false -> ets:delete(sunbeam_props, {Ref, K})
                                    end
                                end,
                                Props
                            ),
                            ets:insert_new(sunbeam_props, {{Ref, '$proto'}, Proto}),
                            ok;
                        _ ->
                            evict_split_props(Ref, Props)
                    end;
                0 ->
                    ok
            end
    end;
promote_split_props_on_read(_, _) ->
    ok.

commit_overlay_prop(Ref, PropKey, Val) when is_integer(Ref) ->
    case ets:lookup_element(sunbeam_props, {Ref, PropKey}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            set_prop_global_heap({ts_obj, Ref}, Ref, PropKey, Val),
            ok;
        '$sunbeam_desc' ->
            set_prop_global_heap({ts_obj, Ref}, Ref, PropKey, Val),
            ok;
        {'$sunbeam_val_desc', _} ->
            set_prop_global_heap({ts_obj, Ref}, Ref, PropKey, Val),
            ok;
        _ ->
            sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
            ets:insert(sunbeam_props, {{Ref, PropKey}, Val}),
            sunbeam_gc:barrier_write(Ref, Val),
            ok
    end.

evict_split_props(Ref, Props) when is_integer(Ref) ->
    ets:delete(sunbeam_props, {Ref, '$proto'}),
    maps:foreach(fun(K, _) -> ets:delete(sunbeam_props, {Ref, K}) end, Props),
    ok;
evict_split_props(_, _) ->
    ok.

materialize_fn_entry(Kind, CallSpec, Name, Arity) ->
    #{
        type => fn,
        call => CallSpec,
        name => Name,
        arity => Arity,
        kind => Kind,
        props => #{
            <<"name">> => {desc, #{value => Name, writable => false, enumerable => false, configurable => true}},
            <<"length">> => {desc, #{value => Arity, writable => false, enumerable => false, configurable => true}}
        },
        rorder => [<<"name">>, <<"length">>],
        proto => default_proto(function),
        extensible => true
    }.

get_regexp_last_index(Ref) ->
    case erlang:get({sunbeam_re_li, Ref}) of
        undefined -> 0;
        '$sunbeam_undef' -> undefined;
        Val -> Val
    end.

set_regexp_last_index(Ref, undefined) ->
    erlang:put({sunbeam_re_li, Ref}, '$sunbeam_undef'),
    undefined;
set_regexp_last_index(Ref, Val) ->
    erlang:put({sunbeam_re_li, Ref}, Val),
    Val.

put_heap({lref, Tab, Id}, Entry) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            put_arena_pdict_entry(Id, Entry),
            ok;
        _ ->
            sunbeam_rt:maybe_escape_val(Entry),
            RealTab = sunbeam_rt:real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, Id),
            ets:insert(RealTab, {Id, Entry}),
            sunbeam_gc:barrier(Entry),
            ok
    end;
put_heap(Ref, #{resync_split := true, props := Props, proto := Proto} = Entry) when is_integer(Ref) ->
    sunbeam_rt:maybe_escape_val(Entry),
    Cleaned = maps:remove(resync_split, Entry),
    case maps:get(frozen, Cleaned, false) orelse maps:get(sealed, Cleaned, false) orelse maps:is_key(watched, Cleaned) of
        true ->
            evict_split_props(Ref, Props),
            put_heap_noscan(Ref, Cleaned);
        false ->
            sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
            Rows = maps:fold(
                fun(K, Desc, Acc) -> [{{Ref, K}, split_prop_row_val(Desc)} | Acc] end,
                [{{Ref, '$proto'}, Proto}],
                Props
            ),
            ets:insert(sunbeam_props, Rows),
            ets:insert(sunbeam_heap, {Ref, Cleaned#{mutable => true, split_props => true}}),
            sunbeam_gc:barrier_write(Ref, Cleaned),
            ok
    end;
put_heap(Ref, Entry) ->
    sunbeam_rt:maybe_escape_val(Entry),
    put_heap_noscan(Ref, Entry).

put_heap_prop_write({lref, Tab, Id}, Entry, _Key) ->
    put_heap_noscan({lref, Tab, Id}, Entry);
put_heap_prop_write(Ref, #{watched := true, props := GProps} = Entry, Key) ->
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
        true ->
            ets:insert(sunbeam_heap, {Ref, Entry#{mutable => true}}),
            case maps:find(Key, GProps) of
                {ok, {v, Val}} -> sunbeam_rt:update_global_key(Key, Val);
                _ -> sunbeam_rt:invalidate_global_key(Key)
            end;
        false ->
            invalidate_prop_write(Ref, Key),
            Entry1 = promote_split_props(Ref, strip_watched_mark_mutable(Entry)),
            ets:insert(sunbeam_heap, {Ref, Entry1})
    end,
    sunbeam_gc:barrier_write(Ref, Entry),
    ok;
put_heap_prop_write(Ref, Entry, _Key) ->
    put_heap_noscan(Ref, Entry).

put_heap_noscan({lref, Tab, Id}, Entry) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            put_arena_pdict_entry(Id, Entry),
            ok;
        _ ->
            RealTab = sunbeam_rt:real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, Id),
            ets:insert(RealTab, {Id, Entry}),
            sunbeam_gc:barrier(Entry),
            ok
    end;
put_heap_noscan(Ref, #{watched := true} = Entry) ->
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
        true ->
            ets:insert(sunbeam_heap, {Ref, Entry#{mutable => true}}),
            case Entry of
                #{split_props := true} -> ok;
                #{props := GProps} -> sunbeam_rt:refresh_global_snap(GProps);
                _ -> sunbeam_rt:invalidate_global_snap()
            end;
        false ->
            invalidate_proto_cache(Ref),
            Entry1 = promote_split_props(Ref, strip_watched_mark_mutable(Entry)),
            ets:insert(sunbeam_heap, {Ref, Entry1})
    end,
    sunbeam_gc:barrier_write(Ref, Entry),
    ok;
put_heap_noscan(Ref, #{mutable := true} = Entry) ->
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    ets:insert(sunbeam_heap, {Ref, Entry}),
    sunbeam_gc:barrier_write(Ref, Entry),
    ok;
put_heap_noscan(Ref, Entry) ->
    sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
    case is_post_init_mut(Ref) of
        false ->
            ets:insert(sunbeam_heap, {Ref, Entry});
        true ->
            sunbeam_rt:invalidate_promoted_ro_obj(Ref),
            ets:insert(sunbeam_heap, {Ref, promote_split_props(Ref, Entry#{mutable => true})})
    end,
    sunbeam_gc:barrier_write(Ref, Entry),
    ok.

is_post_init_mut(Ref) ->
    erlang:get(sunbeam_arena_active) =/= undefined orelse
        (is_integer(Ref) andalso Ref < ?POST_INIT_REF_BASE
         andalso persistent_term:get(sunbeam_ref_base, 0) =:= ?POST_INIT_REF_BASE
         andalso erlang:get(sunbeam_init_phase) =/= true).

put_arena_pdict_entry(Id, #{type := arr} = Entry) ->
    case erlang:get(-Id) of
        {arr, Len, _Flags, Map} ->
            erlang:put(-Id, {arr_slow, Len, 1, Map, Entry});
        {arr_slow, Len, Flags, Map, _Old} ->
            erlang:put(-Id, {arr_slow, Len, Flags, Map, Entry});
        _ ->
            erlang:put(-Id, Entry)
    end;
put_arena_pdict_entry(Id, Entry) ->
    erlang:put(-Id, Entry).

strip_watched_mark_mutable(Entry) ->
    M = maps:remove(ro_promoted, maps:remove(watched, Entry)),
    M#{mutable => true}.

put_heap_new({lref, Tab, Id}, Entry) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            erlang:put(-Id, Entry),
            ok;
        _ ->
            sunbeam_rt:maybe_escape_val(Entry),
            ets:insert(sunbeam_rt:real_arena_tab(Tab), {Id, Entry}),
            ok
    end;
put_heap_new(Ref, Entry) ->
    sunbeam_rt:maybe_escape_val(Entry),
    ets:insert(sunbeam_heap, {Ref, Entry}),
    sunbeam_gc:barrier_write(Ref, Entry),
    ok.

mark_watched({lref, Tab, Id}) ->
    sunbeam_rt:escape_req_arena(),
    case ets:lookup(sunbeam_rt:real_arena_tab(Tab), Id) of
        [{Id, #{watched := true}}] -> ok;
        [{Id, Entry}] ->
            ets:insert(sunbeam_rt:real_arena_tab(Tab), {Id, Entry#{watched => true}}),
            ok;
        [{Id, fn_lite, Kind, CallSpec, Name, Arity}] ->
            Entry = materialize_fn_entry(Kind, CallSpec, Name, Arity),
            ets:insert(sunbeam_rt:real_arena_tab(Tab), {Id, Entry#{watched => true}}),
            ok;
        [] -> ok
    end;
mark_watched(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{watched := true}}] -> ok;
        [{Ref, #{split_props := true, props := Props} = Entry}] ->
            Hydrated = hydrate_split_props(Ref, Entry),
            evict_split_props(Ref, Props),
            Cleaned = maps:remove(split_props, Hydrated),
            ets:insert(sunbeam_heap, {Ref, Cleaned#{watched => true}}),
            ok;
        [{Ref, Entry}] ->
            ets:insert(sunbeam_heap, {Ref, Entry#{watched => true}}),
            ok;
        [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] ->
            Entry = materialize_fn_entry(Kind, CallSpec, Name, Arity),
            ets:insert(sunbeam_heap, {Ref, Entry#{watched => true}}),
            ok;
        [] ->
            case ets:member(sunbeam_arr_len, Ref) of
                true ->
                    Entry = #{
                        type => arr,
                        props => #{},
                        rorder => [],
                        proto => default_proto(array),
                        extensible => true,
                        watched => true
                    },
                    ets:insert(sunbeam_heap, {Ref, Entry}),
                    ok;
                false -> ok
            end
    end.

invalidate_proto_cache(Ref) ->
    case ets:member(sunbeam_promoted_refs, {proto, Ref}) of
        true -> sunbeam_rt:invalidate_promoted_proto_ref(Ref);
        false -> ok
    end,
    case ets:member(sunbeam_promoted_refs, {ro_obj, Ref}) of
        true -> sunbeam_rt:invalidate_promoted_ro_obj(Ref);
        false -> ok
    end,
    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
        true ->
            case get_heap(Ref) of
                #{split_props := true} -> ok;
                #{props := GProps} -> sunbeam_rt:refresh_global_snap(GProps);
                _ -> sunbeam_rt:invalidate_global_snap()
            end;
        false -> ok
    end,
    case ets:member(sunbeam_cached_protos, Ref) of
        true ->
            ets:delete_all_objects(sunbeam_proto_cache),
            ets:delete_all_objects(sunbeam_cached_protos),
            ok;
        false ->
            ok
    end.

invalidate_prop_write(Ref, Key) ->
    case ets:member(sunbeam_promoted_refs, {proto, Ref}) of
        true -> sunbeam_rt:invalidate_promoted_proto_ref(Ref);
        false -> ok
    end,
    case ets:member(sunbeam_promoted_refs, {ro_obj, Ref}) of
        true -> sunbeam_rt:invalidate_promoted_ro_obj(Ref);
        false -> ok
    end,
    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
        true -> sunbeam_rt:invalidate_global_key(Key);
        false -> ok
    end,
    case ets:member(sunbeam_cached_protos, Ref) of
        true ->
            ets:delete_all_objects(sunbeam_proto_cache),
            ets:delete_all_objects(sunbeam_cached_protos),
            ok;
        false ->
            ok
    end.

mark_arr_slow({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, _, M} -> erlang:put(-Id, {arr, Len, 1, M});
                {arr_slow, Len, _, M, E} -> erlang:put(-Id, {arr_slow, Len, 1, M, E});
                _ -> ok
            end;
        _ ->
            ets:update_element(sunbeam_rt:real_arena_tab(Tab), {al, Id}, {3, 1})
    end,
    ok;
mark_arr_slow(Ref) ->
    ets:update_element(sunbeam_arr_len, Ref, [{3, 1}, {4, mutable}]),
    sunbeam_rt:invalidate_ro_arr(Ref),
    ok.

mark_global_arr_mutable(Ref) when is_integer(Ref) ->
    case erlang:get(sunbeam_arena_active) of
        undefined ->
            case ets:lookup(sunbeam_arr_len, Ref) of
                [{Ref, _, _, watched}] ->
                    ets:update_element(sunbeam_arr_len, Ref, {4, mutable}),
                    sunbeam_rt:invalidate_ro_arr(Ref);
                _ ->
                    ok
            end;
        _ ->
            case ets:lookup(sunbeam_arr_len, Ref) of
                [{Ref, _, _, mutable}] ->
                    ok;
                [{Ref, _, _, _}] ->
                    ets:update_element(sunbeam_arr_len, Ref, {4, mutable}),
                    sunbeam_rt:invalidate_ro_arr(Ref);
                [] ->
                    ok
            end
    end;
mark_global_arr_mutable(_) ->
    ok.

arr_len_lookup({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, _} -> [{{al, Id}, Len, Flags}];
                {arr_slow, Len, Flags, _, _} -> [{{al, Id}, Len, Flags}];
                _ -> []
            end;
        _ ->
            ets:lookup(sunbeam_rt:real_arena_tab(Tab), {al, Id})
    end;
arr_len_lookup(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ra(Ref) of
        {dense, Len, _} -> [{Ref, Len, 0}];
        {sparse, Len, _} -> [{Ref, Len, 0}];
        undefined ->
            case ets:lookup(sunbeam_arr_len, Ref) of
                [{Ref, Len, 0, clean}] ->
                    sunbeam_rt:promote_ro_arr(Ref, Len),
                    [{Ref, Len, 0}];
                [{Ref, Len, Flags, _}] ->
                    [{Ref, Len, Flags}];
                [] ->
                    []
            end
    end;
arr_len_lookup(Ref) ->
    case ets:lookup(sunbeam_arr_len, Ref) of
        [{Ref, Len, Flags, _}] -> [{Ref, Len, Flags}];
        [] -> []
    end.

arr_elems_lookup({lref, Tab, Id}, Idx) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _, _, #{Idx := Val}} -> [{{ae, Id, Idx}, Val}];
                {arr_slow, _, _, #{Idx := Val}, _} -> [{{ae, Id, Idx}, Val}];
                _ -> []
            end;
        _ ->
            ets:lookup(sunbeam_rt:real_arena_tab(Tab), {ae, Id, Idx})
    end;
arr_elems_lookup(Ref, Idx) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ra(Ref) of
        {dense, Len, Tuple} when Idx < Len ->
            [{{Ref, Idx}, element(Idx + 1, Tuple)}];
        {dense, _, _} ->
            [];
        {sparse, _, Map} ->
            case maps:find(Idx, Map) of
                {ok, V} -> [{{Ref, Idx}, V}];
                error -> []
            end;
        undefined ->
            ets:lookup(sunbeam_arr_elems, {Ref, Idx})
    end;
arr_elems_lookup(Ref, Idx) ->
    ets:lookup(sunbeam_arr_elems, {Ref, Idx}).

arr_elems_member({lref, Tab, Id}, Idx) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _, _, M} -> maps:is_key(Idx, M);
                {arr_slow, _, _, M, _} -> maps:is_key(Idx, M);
                _ -> false
            end;
        _ ->
            ets:member(sunbeam_rt:real_arena_tab(Tab), {ae, Id, Idx})
    end;
arr_elems_member(Ref, Idx) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ra(Ref) of
        {dense, Len, _} -> Idx >= 0 andalso Idx < Len;
        {sparse, _, Map} -> maps:is_key(Idx, Map);
        undefined -> ets:member(sunbeam_arr_elems, {Ref, Idx})
    end;
arr_elems_member(Ref, Idx) ->
    ets:member(sunbeam_arr_elems, {Ref, Idx}).

arr_elems_put({lref, Tab, Id}, Idx, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, M} ->
                    erlang:put(-Id, {arr, Len, Flags, M#{Idx => Val}});
                {arr_slow, Len, Flags, M, E} ->
                    erlang:put(-Id, {arr_slow, Len, Flags, M#{Idx => Val}, E});
                _ ->
                    ok
            end,
            true;
        _ ->
            sunbeam_rt:maybe_escape_val(Val),
            RealTab = sunbeam_rt:real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, {ae, Id, Idx}),
            Res = ets:insert(RealTab, {{ae, Id, Idx}, Val}),
            sunbeam_gc:barrier(Val),
            Res
    end;
arr_elems_put(Ref, Idx, Val) ->
    sunbeam_rt:maybe_escape_val(Val),
    sunbeam_gc:barrier_ets_old(sunbeam_arr_elems, {Ref, Idx}),
    ets:insert(sunbeam_arr_elems, {{Ref, Idx}, Val}),
    sunbeam_gc:barrier_write(Ref, Val),
    mark_global_arr_mutable(Ref),
    true.

arr_elems_del({lref, Tab, Id}, Idx) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, M} ->
                    erlang:put(-Id, {arr, Len, Flags, maps:remove(Idx, M)});
                {arr_slow, Len, Flags, M, E} ->
                    erlang:put(-Id, {arr_slow, Len, Flags, maps:remove(Idx, M), E});
                _ -> ok
            end,
            true;
        _ ->
            RealTab = sunbeam_rt:real_arena_tab(Tab),
            sunbeam_gc:barrier_ets_old(RealTab, {ae, Id, Idx}),
            ets:delete(RealTab, {ae, Id, Idx})
    end;
arr_elems_del(Ref, Idx) ->
    sunbeam_gc:barrier_ets_old(sunbeam_arr_elems, {Ref, Idx}),
    ets:delete(sunbeam_arr_elems, {Ref, Idx}),
    mark_global_arr_mutable(Ref),
    true.

arr_elems_take({lref, Tab, Id}, Idx) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, #{Idx := Val} = M} ->
                    erlang:put(-Id, {arr, Len, Flags, maps:remove(Idx, M)}),
                    [{{ae, Id, Idx}, Val}];
                {arr_slow, Len, Flags, #{Idx := Val} = M, E} ->
                    erlang:put(-Id, {arr_slow, Len, Flags, maps:remove(Idx, M), E}),
                    [{{ae, Id, Idx}, Val}];
                _ ->
                    []
            end;
        _ ->
            ets:take(sunbeam_rt:real_arena_tab(Tab), {ae, Id, Idx})
    end;
arr_elems_take(Ref, Idx) ->
    Res = ets:take(sunbeam_arr_elems, {Ref, Idx}),
    mark_global_arr_mutable(Ref),
    Res.

arr_len_insert_new({lref, Tab, Id}, Len, Flags) ->
    arr_len_insert({lref, Tab, Id}, Len, Flags);
arr_len_insert_new(Ref, Len, Flags) ->
    ets:insert(sunbeam_arr_len, {Ref, Len, Flags, clean}).

arr_len_insert({lref, Tab, Id}, Len, Flags) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _, _, M} -> erlang:put(-Id, {arr, Len, Flags, M});
                {arr_slow, _, _, M, E} -> erlang:put(-Id, {arr_slow, Len, Flags, M, E});
                _ -> erlang:put(-Id, {arr, Len, Flags, #{}})
            end,
            true;
        _ ->
            ets:insert(sunbeam_rt:real_arena_tab(Tab), {{al, Id}, Len, Flags})
    end;
arr_len_insert(Ref, Len, Flags) ->
    case ets:update_element(sunbeam_arr_len, Ref, [{2, Len}, {3, Flags}]) of
        true ->
            mark_global_arr_mutable(Ref),
            true;
        false ->
            ets:insert(sunbeam_arr_len, {Ref, Len, Flags, clean})
    end.

arr_len_incr({lref, Tab, Id}, Delta) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, M} ->
                    NewLen = Len + Delta,
                    erlang:put(-Id, {arr, NewLen, Flags, M}),
                    NewLen;
                {arr_slow, Len, Flags, M, E} ->
                    NewLen = Len + Delta,
                    erlang:put(-Id, {arr_slow, NewLen, Flags, M, E}),
                    NewLen
            end;
        _ ->
            ets:update_counter(sunbeam_rt:real_arena_tab(Tab), {al, Id}, {2, Delta})
    end;
arr_len_incr(Ref, Delta) ->
    NewLen = ets:update_counter(sunbeam_arr_len, Ref, {2, Delta}),
    mark_global_arr_mutable(Ref),
    NewLen.

arr_get_len({lref, Tab, Id}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, _, _} -> Len;
                {arr_slow, Len, _, _, _} -> Len;
                _ -> 0
            end;
        _ ->
            try ets:lookup_element(sunbeam_rt:real_arena_tab(Tab), {al, Id}, 2)
            catch error:badarg -> 0
            end
    end;
arr_get_len(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ra(Ref) of
        {dense, Len, _} -> Len;
        {sparse, Len, _} -> Len;
        undefined ->
            case ets:lookup(sunbeam_arr_len, Ref) of
                [{Ref, Len, 0, clean}] ->
                    sunbeam_rt:promote_ro_arr(Ref, Len),
                    Len;
                [{Ref, Len, _, _}] ->
                    Len;
                [] ->
                    0
            end
    end;
arr_get_len(Ref) ->
    try ets:lookup_element(sunbeam_arr_len, Ref, 2)
    catch error:badarg -> 0
    end.

str_len(Bin) when is_binary(Bin) ->
    string_utf16_len(Bin).

arr_set_len({lref, Tab, Id}, NewLen) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _, Flags, M} -> erlang:put(-Id, {arr, NewLen, Flags, M});
                {arr_slow, _, Flags, M, E} -> erlang:put(-Id, {arr_slow, NewLen, Flags, M, E});
                _ -> erlang:put(-Id, {arr, NewLen, 0, #{}})
            end,
            ok;
        _ ->
            ets:update_element(sunbeam_rt:real_arena_tab(Tab), {al, Id}, {2, NewLen}),
            ok
    end;
arr_set_len(Ref, NewLen) ->
    ets:update_element(sunbeam_arr_len, Ref, {2, NewLen}),
    mark_global_arr_mutable(Ref),
    ok.

arr_delete_range(_Ref, From, To) when From >= To ->
    ok;
arr_delete_range({lref, Tab, Id} = Ref, From, To) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, M} ->
                    M1 = maps:filter(fun(K, _) -> K < From end, M),
                    erlang:put(-Id, {arr, Len, Flags, M1}),
                    ok;
                {arr_slow, Len, Flags, M, E} ->
                    M1 = maps:filter(fun(K, _) -> K < From end, M),
                    erlang:put(-Id, {arr_slow, Len, Flags, M1, E}),
                    ok;
                _ -> ok
            end;
        _ ->
            case (To - From) > 256 of
                true ->
                    ets:select_delete(sunbeam_rt:real_arena_tab(Tab), [{{{ae, Id, '$1'}, '_'}, [{'>=', '$1', From}], [true]}]),
                    ok;
                false ->
                    ets:delete(sunbeam_rt:real_arena_tab(Tab), {ae, Id, From}),
                    arr_delete_range(Ref, From + 1, To)
            end
    end;
arr_delete_range(Ref, From, To) when (To - From) > 256 ->
    ets:select_delete(sunbeam_arr_elems, [{{{Ref, '$1'}, '_'}, [{'>=', '$1', From}], [true]}]),
    mark_global_arr_mutable(Ref),
    ok;
arr_delete_range(Ref, From, To) ->
    arr_delete_range_small(Ref, From, To),
    mark_global_arr_mutable(Ref),
    ok.

arr_delete_range_small(_Ref, From, To) when From >= To -> ok;
arr_delete_range_small(Ref, From, To) ->
    ets:delete(sunbeam_arr_elems, {Ref, From}),
    arr_delete_range_small(Ref, From + 1, To).

is_object_like({Tag, _Ref}) when
    Tag =:= ts_obj; Tag =:= ts_arr; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_buf; Tag =:= ts_typed_arr; Tag =:= ts_map; Tag =:= ts_set;
    Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err;
    Tag =:= ts_proxy ->
    true;
is_object_like({ts_fast_fn, _, _, _, _}) ->
    true;
is_object_like(_) ->
    false.

%%====================================================================
%% Construction
%%====================================================================

new_object() ->
    new_object_with_proto(default_proto(object)).

%% Single-insert object literal constructor (1 ETS insert instead of 2N+1!)
new_object([]) ->
    new_object_with_proto(default_proto(object));
new_object(Pairs) when is_list(Pairs) ->
    Proto0 = default_proto(object),
    {Props, OrderRev, Proto} = build_obj_pairs(Pairs, #{}, [], Proto0),
    Ref = alloc_ref(),
    Entry = #{
        type => obj,
        props => Props,
        rorder => OrderRev,
        proto => Proto,
        extensible => true
    },
    put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

build_obj_pairs([], Props, OrderRev, Proto) ->
    {Props, OrderRev, Proto};
build_obj_pairs([{<<"__proto__">>, V} | Rest], Props, OrderRev, Proto) ->
    NewProto = case V =:= null orelse is_object_like(V) of
        true -> V;
        false -> Proto
    end,
    build_obj_pairs(Rest, Props, OrderRev, NewProto);
build_obj_pairs([{K, V} | Rest], Props, OrderRev, Proto) ->
    PropKey = if is_binary(K) -> K; true -> to_prop_key(K) end,
    case maps:is_key(PropKey, Props) of
        true ->
            build_obj_pairs(Rest, Props#{PropKey => {v, V}}, OrderRev, Proto);
        false ->
            build_obj_pairs(Rest, Props#{PropKey => {v, V}}, [PropKey | OrderRev], Proto)
    end.

new_object_from_map(PropsMap, Order) ->
    Ref = alloc_ref(),
    Entry = #{
        type => obj,
        props => PropsMap,
        order => Order,
        proto => default_proto(object),
        extensible => true
    },
    put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

new_object_with_proto(Proto) ->
    Ref = alloc_ref(),
    Entry = #{
        type => obj,
        props => #{},
        order => [],
        proto => Proto,
        extensible => true
    },
    put_heap_new(Ref, Entry),
    {ts_obj, Ref}.

new_array() ->
    Ref = alloc_ref(),
    case Ref of
        {lref, Tab, Id} ->
            case erlang:get(sunbeam_arena_pdict) of
                Tab ->
                    erlang:put(-Id, {arr, 0, 0, #{}}),
                    {ts_arr, Ref};
                _ ->
                    arr_len_insert_new(Ref, 0, 0),
                    {ts_arr, Ref}
            end;
        _ ->
            arr_len_insert_new(Ref, 0, 0),
            {ts_arr, Ref}
    end.

new_array([]) ->
    new_array();
new_array(Elems) when is_list(Elems) ->
    Ref = alloc_ref(),
    case Ref of
        {lref, Tab, Id} ->
            case erlang:get(sunbeam_arena_pdict) of
                Tab ->
                    {Map, Len} = list_to_idx_map(Elems, 0, #{}),
                    erlang:put(-Id, {arr, Len, 0, Map}),
                    {ts_arr, Ref};
                _ ->
                    {Rows, Len} = list_to_arr_rows(Elems, Ref, 0, []),
                    arr_elems_insert_rows(Ref, Rows),
                    arr_len_insert_new(Ref, Len, 0),
                    {ts_arr, Ref}
            end;
        _ ->
            {Rows, Len} = list_to_arr_rows(Elems, Ref, 0, []),
            arr_elems_insert_rows(Ref, Rows),
            arr_len_insert_new(Ref, Len, 0),
            {ts_arr, Ref}
    end.

new_array_rev(_Rev, 0) ->
    new_array();
new_array_rev(Rev, Len) ->
    Ref = alloc_ref(),
    case Ref of
        {lref, Tab, Id} ->
            case erlang:get(sunbeam_arena_pdict) of
                Tab ->
                    Map = rev_list_to_idx_map(Rev, Len - 1, #{}),
                    erlang:put(-Id, {arr, Len, 0, Map}),
                    {ts_arr, Ref};
                _ ->
                    Rows = rev_list_to_arr_rows(Rev, Ref, Len - 1, []),
                    arr_elems_insert_rows(Ref, Rows),
                    arr_len_insert_new(Ref, Len, 0),
                    {ts_arr, Ref}
            end;
        _ ->
            Rows = rev_list_to_arr_rows(Rev, Ref, Len - 1, []),
            arr_elems_insert_rows(Ref, Rows),
            arr_len_insert_new(Ref, Len, 0),
            {ts_arr, Ref}
    end.

new_match_array(Elems, Index, Input, Groups) ->
    Ref = alloc_ref(),
    Entry = #{
        type => arr,
        props => #{
            <<"index">> => {v, Index},
            <<"input">> => {v, Input},
            <<"groups">> => {v, Groups}
        },
        rorder => [<<"groups">>, <<"input">>, <<"index">>],
        proto => default_proto(array),
        extensible => true
    },
    case Ref of
        {lref, Tab, Id} ->
            case erlang:get(sunbeam_arena_pdict) of
                Tab ->
                    {Map, Len} = list_to_idx_map(Elems, 0, #{}),
                    erlang:put(-Id, {arr_slow, Len, 1, Map, Entry}),
                    {ts_arr, Ref};
                _ ->
                    {Rows, Len} = list_to_arr_rows(Elems, Ref, 0, []),
                    case Rows of [] -> ok; _ -> arr_elems_insert_rows(Ref, Rows) end,
                    arr_len_insert_new(Ref, Len, 1),
                    put_heap_new(Ref, Entry),
                    {ts_arr, Ref}
            end;
        _ ->
            {Rows, Len} = list_to_arr_rows(Elems, Ref, 0, []),
            case Rows of
                [] -> ok;
                _ -> arr_elems_insert_rows(Ref, Rows)
            end,
            arr_len_insert_new(Ref, Len, 1),
            put_heap_new(Ref, Entry),
            {ts_arr, Ref}
    end.

list_to_idx_map([], Idx, Map) -> {Map, Idx};
list_to_idx_map([H | T], Idx, Map) -> list_to_idx_map(T, Idx + 1, Map#{Idx => H}).

rev_list_to_idx_map([], _Idx, Map) -> Map;
rev_list_to_idx_map([H | T], Idx, Map) -> rev_list_to_idx_map(T, Idx - 1, Map#{Idx => H}).

arr_elems_insert_rows({lref, Tab, Id}, Rows) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, Flags, M0} ->
                    M1 = lists:foldl(fun({{ae, _, Idx}, V}, Acc) -> Acc#{Idx => V} end, M0, Rows),
                    erlang:put(-Id, {arr, Len, Flags, M1});
                {arr_slow, Len, Flags, M0, E} ->
                    M1 = lists:foldl(fun({{ae, _, Idx}, V}, Acc) -> Acc#{Idx => V} end, M0, Rows),
                    erlang:put(-Id, {arr_slow, Len, Flags, M1, E});
                _ ->
                    ok
            end,
            true;
        _ ->
            Res = ets:insert(sunbeam_rt:real_arena_tab(Tab), Rows),
            sunbeam_gc:barrier_rows(Rows),
            Res
    end;
arr_elems_insert_rows(Ref, Rows) ->
    ets:insert(sunbeam_arr_elems, Rows),
    if is_integer(Ref), Ref < ?POST_INIT_REF_BASE -> sunbeam_gc:remember(Ref); true -> ok end,
    sunbeam_gc:barrier_rows(Rows),
    mark_global_arr_mutable(Ref),
    true.

list_to_arr_rows([], _Ref, Idx, Acc) -> {Acc, Idx};
list_to_arr_rows([H | T], {lref, _Tab, Id} = Ref, Idx, Acc) ->
    list_to_arr_rows(T, Ref, Idx + 1, [{{ae, Id, Idx}, H} | Acc]);
list_to_arr_rows([H | T], Ref, Idx, Acc) ->
    sunbeam_rt:maybe_escape_val(H),
    list_to_arr_rows(T, Ref, Idx + 1, [{{Ref, Idx}, H} | Acc]).

rev_list_to_arr_rows([], _Ref, _Idx, Acc) -> Acc;
rev_list_to_arr_rows([H | T], {lref, _Tab, Id} = Ref, Idx, Acc) ->
    rev_list_to_arr_rows(T, Ref, Idx - 1, [{{ae, Id, Idx}, H} | Acc]);
rev_list_to_arr_rows([H | T], Ref, Idx, Acc) ->
    sunbeam_rt:maybe_escape_val(H),
    rev_list_to_arr_rows(T, Ref, Idx - 1, [{{Ref, Idx}, H} | Acc]).

new_regexp(PatternBin, FlagsBin) ->
    sunbeam_builtins:make_regexp(PatternBin, FlagsBin).

new_bigint(Int) when is_integer(Int) ->
    {ts_bigint, Int};
new_bigint({ts_bigint, Int}) ->
    {ts_bigint, Int};
new_bigint(Bin) when is_binary(Bin) ->
    S = string:trim(Bin),
    Int = case S of
        <<>> -> 0;
        <<"0x", Hex/binary>> -> binary_to_integer(Hex, 16);
        <<"0X", Hex/binary>> -> binary_to_integer(Hex, 16);
        <<"-0x", Hex/binary>> -> -binary_to_integer(Hex, 16);
        <<"-0X", Hex/binary>> -> -binary_to_integer(Hex, 16);
        <<"0b", Bits/binary>> -> binary_to_integer(Bits, 2);
        <<"0B", Bits/binary>> -> binary_to_integer(Bits, 2);
        <<"0o", Oct/binary>> -> binary_to_integer(Oct, 8);
        <<"0O", Oct/binary>> -> binary_to_integer(Oct, 8);
        <<"+", Rest/binary>> -> binary_to_integer(Rest, 10);
        _ ->
            try binary_to_integer(S, 10)
            catch _:_ ->
                sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"SyntaxError">>, <<"Cannot convert ", S/binary, " to a BigInt">>))
            end
    end,
    {ts_bigint, Int};
new_bigint(F) when is_float(F) ->
    case trunc(F) == F of
        true -> {ts_bigint, trunc(F)};
        false -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Cannot convert non-integer float to BigInt">>))
    end;
new_bigint(true) -> {ts_bigint, 1};
new_bigint(false) -> {ts_bigint, 0};
new_bigint(Other) ->
    new_bigint(to_string(Other)).

json_parse(JsonBin) ->
    sunbeam_builtins:json_parse(JsonBin, undefined).

default_proto(Name) ->
    sunbeam_rt:get_state({proto, Name}, undefined).

%%====================================================================
%% Property Order Helpers (O(1) reversed rorder + legacy forward order)
%%====================================================================

entry_order(#{rorder := [], order := Order}) -> Order;
entry_order(#{rorder := RevOrder}) -> lists:reverse(RevOrder);
entry_order(#{order := Order}) -> Order;
entry_order(_) -> [].

entry_add_key(#{rorder := RevOrder} = Entry, Key) ->
    Entry#{rorder := [Key | RevOrder]};
entry_add_key(#{order := []} = Entry, Key) ->
    maps:remove(order, Entry#{rorder => [Key]});
entry_add_key(#{order := Order} = Entry, Key) ->
    maps:remove(order, Entry#{rorder => [Key | lists:reverse(Order)]});
entry_add_key(Entry, Key) ->
    Entry#{rorder => [Key]}.

entry_del_key(#{rorder := RevOrder} = Entry, Key) ->
    Entry#{rorder := lists:delete(Key, RevOrder)};
entry_del_key(#{order := Order} = Entry, Key) ->
    Entry#{order := lists:delete(Key, Order)};
entry_del_key(Entry, _Key) ->
    Entry.

%%====================================================================
%% Property Descriptors & Object/Array Helpers
%%====================================================================

define_getter(Obj, Key, Fn) ->
    PropKey = to_prop_key(Key),
    Ref = heap_ref(Obj),
    Entry = #{props := Props} = get_heap_internal(Ref),
    ExistingSet = case maps:find(PropKey, Props) of
        {ok, {desc, #{set := S}}} -> S;
        _ -> undefined
    end,
    Desc = {desc, #{get => Fn, set => ExistingSet, enumerable => true, configurable => true}},
    Entry1 = Entry#{props => Props#{PropKey => Desc}},
    Entry2 = case maps:is_key(PropKey, Props) orelse is_collection_entry(Entry) of
        true -> Entry1;
        false -> entry_add_key(Entry1, PropKey)
    end,
    case Entry of
        #{split_props := true} when is_integer(Ref) ->
            ets:insert(sunbeam_props, {{Ref, PropKey}, '$sunbeam_desc'});
        _ -> ok
    end,
    sunbeam_rt:maybe_escape_for_target(Ref, Fn),
    put_heap_noscan(Ref, Entry2),
    Obj.

define_setter(Obj, Key, Fn) ->
    PropKey = to_prop_key(Key),
    Ref = heap_ref(Obj),
    Entry = #{props := Props} = get_heap_internal(Ref),
    ExistingGet = case maps:find(PropKey, Props) of
        {ok, {desc, #{get := G}}} -> G;
        _ -> undefined
    end,
    Desc = {desc, #{get => ExistingGet, set => Fn, enumerable => true, configurable => true}},
    Entry1 = Entry#{props => Props#{PropKey => Desc}},
    Entry2 = case maps:is_key(PropKey, Props) orelse is_collection_entry(Entry) of
        true -> Entry1;
        false -> entry_add_key(Entry1, PropKey)
    end,
    case Entry of
        #{split_props := true} when is_integer(Ref) ->
            ets:insert(sunbeam_props, {{Ref, PropKey}, '$sunbeam_desc'});
        _ -> ok
    end,
    sunbeam_rt:maybe_escape_for_target(Ref, Fn),
    put_heap_noscan(Ref, Entry2),
    Obj.

define_property({ts_proxy, PRef}, Key, DescMap) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'defineProperty' on a revoked proxy">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"defineProperty">>) of
                undefined -> define_property(Target, Key, DescMap);
                null -> define_property(Target, Key, DescMap);
                Trap ->
                    DescObj = desc_map_to_js(DescMap),
                    sunbeam_rt:call(Trap, Handler, [Target, to_prop_key(Key), DescObj]),
                    {ts_proxy, PRef}
            end
    end;
define_property({ts_fast_fn, _, _, _, _} = Fn, Key, DescMap) when is_map(DescMap) ->
    PropKey = to_prop_key(Key),
    fast_fn_define_prop(Fn, PropKey, DescMap),
    Fn;
define_property({ts_regexp, Ref} = ReObj, <<"lastIndex">>, DescMap) when is_map(DescMap) ->
    case maps:find(value, DescMap) of
        {ok, Val} -> set_regexp_last_index(Ref, Val);
        error -> ok
    end,
    ReObj;
define_property(Obj, Key, DescMap) when is_map(DescMap) ->
    PropKey = to_prop_key(Key),
    case Obj of
        {ts_obj, Ref} when is_integer(Ref) ->
            case erlang:get(sunbeam_iso_g) of
                IsoG when is_pid(IsoG) ->
                    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                        true ->
                            sunbeam_rt:maybe_escape_val(DescMap),
                            Stored = case maps:is_key(get, DescMap) orelse maps:is_key(set, DescMap) of
                                true -> {iso_desc, DescMap};
                                false -> maps:get(value, DescMap, undefined)
                            end,
                            sunbeam_gc:barrier_ets_old(sunbeam_state, {iso_g, IsoG, PropKey}),
                            ets:insert(sunbeam_state, {{iso_g, IsoG, PropKey}, Stored}),
                            sunbeam_gc:barrier(Stored),
                            Obj;
                        false ->
                            define_property_global_real(Obj, PropKey, DescMap)
                    end;
                _ ->
                    define_property_global_real(Obj, PropKey, DescMap)
            end;
        _ ->
            define_property_global_real(Obj, PropKey, DescMap)
    end.

define_property_global_real(Obj, PropKey, DescMap) ->
    Ref = heap_ref(Obj),
    IsAccessor = maps:is_key(get, DescMap) orelse maps:is_key(set, DescMap),
    IsData = maps:is_key(value, DescMap) orelse maps:is_key(writable, DescMap),
    IsGeneric = (not IsAccessor) andalso (not IsData),
    if is_integer(Ref) ->
           case IsGeneric of
               true -> sunbeam_rt:overlay_flush_if_obj(Ref);
               false -> sunbeam_rt:overlay_del_obj(Ref, PropKey)
           end;
       true -> ok
    end,
    Entry = #{props := Props, extensible := Ext} = get_heap_for_write(Ref),
    Exists = maps:is_key(PropKey, Props),
    case (not Exists) andalso (not Ext) of
        true ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot define property on non-extensible object">>));
        false ->
            ok
    end,
    FinalDesc = case Exists of
        true ->
            OldMap = normalize_desc(maps:get(PropKey, Props)),
            case maps:get(configurable, OldMap, true) of
                false ->
                    %% Allow value change only if writable; generic/same attrs merge cleanly
                    {desc, maps:merge(OldMap, DescMap)};
                true ->
                    case IsGeneric of
                        true ->
                            %% ECMAScript 10.1.6.3: generic descriptor preserves existing accessor/data kind
                            {desc, maps:merge(OldMap, DescMap)};
                        false ->
                            OldIsAccessor = maps:is_key(get, OldMap) orelse maps:is_key(set, OldMap),
                            BaseMap = case IsAccessor =:= OldIsAccessor of
                                true -> OldMap;
                                false ->
                                    #{
                                        enumerable => maps:get(enumerable, OldMap, false),
                                        configurable => maps:get(configurable, OldMap, false)
                                    }
                            end,
                            build_desc(DescMap, IsAccessor, BaseMap)
                    end
            end;
        false ->
            build_desc(DescMap, IsAccessor, #{})
    end,
    case Obj of
        {ts_arr, _} ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    Len = arr_get_len(Ref),
                    case FinalDesc of
                        {desc, #{value := Val, writable := true, enumerable := true, configurable := true}} ->
                            arr_elems_put(Ref, Idx, Val),
                            if Idx >= Len -> arr_set_len(Ref, Idx + 1); true -> ok end,
                            Obj;
                        _ ->
                            mark_arr_slow(Ref),
                            Entry1 = Entry#{props => Props#{PropKey => FinalDesc}},
                            Entry2 = if Exists -> Entry1; true -> entry_add_key(Entry1, PropKey) end,
                            arr_elems_del(Ref, Idx),
                            if Idx >= Len -> arr_set_len(Ref, Idx + 1); true -> ok end,
                            sunbeam_rt:maybe_escape_for_target(Ref, FinalDesc),
                            put_heap_noscan(Ref, Entry2),
                            Obj
                    end;
                false ->
                    mark_arr_slow(Ref),
                    Entry1 = Entry#{props => Props#{PropKey => FinalDesc}},
                    Entry2 = if Exists -> Entry1; true -> entry_add_key(Entry1, PropKey) end,
                    sunbeam_rt:maybe_escape_for_target(Ref, FinalDesc),
                    put_heap_noscan(Ref, Entry2),
                    Obj
            end;
        _ ->
            StoredDesc = case FinalDesc of
                {desc, #{value := PlainVal, writable := true, enumerable := true, configurable := true}} ->
                    {v, PlainVal};
                _ ->
                    FinalDesc
            end,
            case Entry of
                #{split_props := true} when is_integer(Ref) ->
                    case StoredDesc of
                        {v, SplitVal} ->
                            sunbeam_rt:maybe_escape_for_target(Ref, SplitVal),
                            sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
                            ets:insert(sunbeam_props, {{Ref, PropKey}, SplitVal}),
                            sunbeam_gc:barrier_write(Ref, SplitVal);
                        _ ->
                            RowVal = split_prop_row_val(StoredDesc),
                            sunbeam_rt:maybe_escape_for_target(Ref, RowVal),
                            sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
                            ets:insert(sunbeam_props, {{Ref, PropKey}, RowVal}),
                            sunbeam_gc:barrier_write(Ref, RowVal)
                    end;
                _ -> ok
            end,
            Entry1 = Entry#{props => Props#{PropKey => StoredDesc}},
            Entry2 = if Exists orelse (element(1, Obj) =:= ts_map) orelse (element(1, Obj) =:= ts_set) -> Entry1;
                        true -> entry_add_key(Entry1, PropKey)
                     end,
            sunbeam_rt:maybe_escape_for_target(Ref, StoredDesc),
            put_heap_noscan(Ref, Entry2),
            Obj
    end.

%% Fast Object.defineProperty descriptor extraction for plain objects whose
%% prototype is null or Object.prototype (avoids 6x has_prop + 4x get_prop + 2x proto walks).
js_obj_to_desc_map_fast({ts_obj, Ref} = DescObj) ->
    case get_heap_internal(Ref) of
        #{type := obj, props := Props, proto := Proto}
          when Proto =:= null; Proto =:= undefined ->
            extract_desc_from_props(Props, DescObj);
        #{type := obj, props := Props, proto := Proto} ->
            case Proto =:= default_proto(object) of
                true ->
                    %% Object.prototype normally has none of value/writable/enumerable/configurable/get/set;
                    %% verify only if Object.prototype was not polluted (fast const_or_pt_pc check).
                    case Proto of
                        {ts_obj, PRef} when is_integer(PRef) ->
                            case const_or_pt_pc(PRef) of
                                ChainMap when is_map(ChainMap),
                                              not is_map_key(<<"value">>, ChainMap),
                                              not is_map_key(<<"writable">>, ChainMap),
                                              not is_map_key(<<"enumerable">>, ChainMap),
                                              not is_map_key(<<"configurable">>, ChainMap),
                                              not is_map_key(<<"get">>, ChainMap),
                                              not is_map_key(<<"set">>, ChainMap) ->
                                    extract_desc_from_props(Props, DescObj);
                                _ ->
                                    fallback
                            end;
                        _ ->
                            fallback
                    end;
                false ->
                    fallback
            end;
        _ ->
            fallback
    end;
js_obj_to_desc_map_fast(_) ->
    fallback.

extract_desc_from_props(Props, Recv) ->
    M0 = case maps:find(<<"value">>, Props) of
        {ok, D1} -> #{value => eval_desc_get(D1, Recv)};
        error -> #{}
    end,
    M1 = case maps:find(<<"writable">>, Props) of
        {ok, D2} -> M0#{writable => to_bool(eval_desc_get(D2, Recv))};
        error -> M0
    end,
    M2 = case maps:find(<<"enumerable">>, Props) of
        {ok, D3} -> M1#{enumerable => to_bool(eval_desc_get(D3, Recv))};
        error -> M1
    end,
    M3 = case maps:find(<<"configurable">>, Props) of
        {ok, D4} -> M2#{configurable => to_bool(eval_desc_get(D4, Recv))};
        error -> M2
    end,
    M4 = case maps:find(<<"get">>, Props) of
        {ok, D5} -> M3#{get => eval_desc_get(D5, Recv)};
        error -> M3
    end,
    case maps:find(<<"set">>, Props) of
        {ok, D6} -> M4#{set => eval_desc_get(D6, Recv)};
        error -> M4
    end.

build_desc(DescMap, true, OldMap) ->
    {desc, #{
        get => maps:get(get, DescMap, maps:get(get, OldMap, undefined)),
        set => maps:get(set, DescMap, maps:get(set, OldMap, undefined)),
        enumerable => maps:get(enumerable, DescMap, maps:get(enumerable, OldMap, false)),
        configurable => maps:get(configurable, DescMap, maps:get(configurable, OldMap, false))
    }};
build_desc(DescMap, false, OldMap) ->
    {desc, #{
        value => maps:get(value, DescMap, maps:get(value, OldMap, undefined)),
        writable => maps:get(writable, DescMap, maps:get(writable, OldMap, false)),
        enumerable => maps:get(enumerable, DescMap, maps:get(enumerable, OldMap, false)),
        configurable => maps:get(configurable, DescMap, maps:get(configurable, OldMap, false))
    }}.

normalize_desc({v, Val}) ->
    #{value => Val, writable => true, enumerable => true, configurable => true};
normalize_desc({desc, M}) ->
    M.

desc_map_to_js(M) ->
    Pairs = maps:fold(
        fun(K, V, Acc) -> [{atom_to_binary(K, utf8), V} | Acc] end,
        [],
        M
    ),
    new_object(Pairs).

get_own_property_descriptor({ts_proxy, PRef}, Key) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Proxy revoked">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"getOwnPropertyDescriptor">>) of
                undefined -> get_own_property_descriptor(Target, Key);
                null -> get_own_property_descriptor(Target, Key);
                Trap -> sunbeam_rt:call(Trap, Handler, [Target, to_prop_key(Key)])
            end
    end;
get_own_property_descriptor({ts_fast_fn, _, _, Name, Arity} = Fn, Key) ->
    PropKey = to_prop_key(Key),
    case fast_fn_get_desc(Fn, PropKey) of
        {ok, Desc} ->
            desc_map_to_js(normalize_desc(Desc));
        error ->
            case PropKey of
                <<"name">> ->
                    desc_map_to_js(#{value => Name, writable => false, enumerable => false, configurable => true});
                <<"length">> ->
                    desc_map_to_js(#{value => Arity, writable => false, enumerable => false, configurable => true});
                _ ->
                    undefined
            end
    end;
get_own_property_descriptor(Obj, Key) ->
    case Obj of
        {ts_obj, Ref} when is_integer(Ref) ->
            case erlang:get(sunbeam_iso_g) of
                IsoG when is_pid(IsoG) ->
                    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                        true ->
                            PropKey = to_prop_key(Key),
                            case ets:lookup_element(sunbeam_state, {iso_g, IsoG, PropKey}, 2, '$sunbeam_iso_miss') of
                                '$sunbeam_iso_miss' -> get_own_property_descriptor_real(Obj, PropKey);
                                {iso_desc, DM} -> desc_map_to_js(DM);
                                Val -> desc_map_to_js(#{value => Val, writable => true, enumerable => true, configurable => true})
                            end;
                        false ->
                            get_own_property_descriptor_real(Obj, Key)
                    end;
                _ ->
                    get_own_property_descriptor_real(Obj, Key)
            end;
        _ ->
            get_own_property_descriptor_real(Obj, Key)
    end.

get_own_property_descriptor_real(Obj, Key) ->
    case is_object_like(Obj) of
        false -> undefined;
        true ->
            PropKey = to_prop_key(Key),
            Ref = heap_ref(Obj),
            Entry = get_heap_internal(Ref),
            case Obj of
                {ts_arr, _} ->
                    case PropKey of
                        <<"length">> ->
                            desc_map_to_js(#{value => arr_get_len(Ref), writable => true, enumerable => false, configurable => false});
                        _ ->
                            case is_array_index(PropKey) of
                                {ok, Idx} ->
                                    case arr_elems_lookup(Ref, Idx) of
                                        [{_, Val}] ->
                                            desc_map_to_js(#{value => Val, writable => true, enumerable => true, configurable => true});
                                        [] ->
                                            lookup_own_desc(Entry, PropKey)
                                    end;
                                false ->
                                    lookup_own_desc(Entry, PropKey)
                            end
                    end;
                {ts_regexp, _} when PropKey =:= <<"lastIndex">> ->
                    desc_map_to_js(#{value => get_regexp_last_index(Ref), writable => true, enumerable => false, configurable => false});
                _ ->
                    lookup_own_desc(Entry, PropKey)
            end
    end.

lookup_own_desc(#{props := Props}, PropKey) ->
    case maps:find(PropKey, Props) of
        {ok, D} -> desc_map_to_js(normalize_desc(D));
        error -> undefined
    end.

array_push({ts_arr, _Ref} = Arr, Val) ->
    _ = array_push_len(Arr, Val),
    Arr;
array_push(Obj, Val) ->
    Len = to_uint32(get_prop(Obj, <<"length">>)),
    set_prop(Obj, Len, Val),
    set_prop(Obj, <<"length">>, Len + 1),
    Obj.

array_push_len({ts_arr, {lref, Tab, Id} = Ref}, Val) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, 0, M} ->
                    NewLen = Len + 1,
                    erlang:put(-Id, {arr, NewLen, 0, M#{Len => Val}}),
                    NewLen;
                {arr, Len, _Flags, _M} ->
                    _ = set_prop({ts_arr, Ref}, Len, Val),
                    arr_get_len(Ref);
                {arr_slow, Len, _Flags, _M, _E} ->
                    _ = set_prop({ts_arr, Ref}, Len, Val),
                    arr_get_len(Ref);
                _ ->
                    0
            end;
        _ ->
            case ets:lookup(sunbeam_rt:real_arena_tab(Tab), {al, Id}) of
                [{_, _Len, 0}] ->
                    NewLen = arr_len_incr(Ref, 1),
                    arr_elems_put(Ref, NewLen - 1, Val),
                    NewLen;
                [{_, Len, _Flags}] ->
                    _ = set_prop({ts_arr, Ref}, Len, Val),
                    arr_get_len(Ref);
                [] ->
                    0
            end
    end;
array_push_len({ts_arr, Ref}, Val) ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            NewLen = arr_len_incr(Ref, 1),
            arr_elems_put(Ref, NewLen - 1, Val),
            NewLen;
        [{_, Len, _Flags}] ->
            _ = set_prop({ts_arr, Ref}, Len, Val),
            arr_get_len(Ref);
        [] ->
            0
    end;
array_push_len(Obj, Val) ->
    Len = to_uint32(get_prop(Obj, <<"length">>)),
    set_prop(Obj, Len, Val),
    NewLen = Len + 1,
    set_prop(Obj, <<"length">>, NewLen),
    NewLen.

array_push_many({ts_arr, Ref}, []) ->
    arr_get_len(Ref);
array_push_many({ts_arr, Ref}, [Val]) ->
    array_push_len({ts_arr, Ref}, Val);
array_push_many({ts_arr, Ref} = Arr, Vals) when is_list(Vals) ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            Count = length(Vals),
            NewLen = arr_len_incr(Ref, Count),
            StartIdx = NewLen - Count,
            {Rows, _} = list_to_arr_rows(Vals, Ref, StartIdx, []),
            arr_elems_insert_rows(Ref, Rows),
            NewLen;
        _ ->
            lists:foreach(fun(V) -> array_push(Arr, V) end, Vals),
            arr_get_len(Ref)
    end;
array_push_many(Obj, Vals) when is_list(Vals) ->
    lists:foreach(fun(V) -> array_push(Obj, V) end, Vals),
    to_uint32(get_prop(Obj, <<"length">>)).

array_pop({ts_arr, {lref, Tab, Id} = Ref}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, 0, _, _} -> undefined;
                {arr_slow, 0, _, _, _} -> undefined;
                {arr, Len, Flags, M} ->
                    LastIdx = Len - 1,
                    Val = maps:get(LastIdx, M, undefined),
                    erlang:put(-Id, {arr, LastIdx, Flags, maps:remove(LastIdx, M)}),
                    Val;
                {arr_slow, Len, Flags, M, E} ->
                    LastIdx = Len - 1,
                    Val = maps:get(LastIdx, M, undefined),
                    erlang:put(-Id, {arr_slow, LastIdx, Flags, maps:remove(LastIdx, M), E}),
                    Val;
                _ -> undefined
            end;
        _ ->
            case ets:lookup(sunbeam_rt:real_arena_tab(Tab), {al, Id}) of
                [{_, 0, _}] -> undefined;
                [{_, Len, Flags}] ->
                    LastIdx = Len - 1,
                    Val = case arr_elems_take(Ref, LastIdx) of
                        [{_, V}] -> V;
                        [] -> undefined
                    end,
                    arr_len_insert(Ref, LastIdx, Flags),
                    Val;
                [] -> undefined
            end
    end;
array_pop({ts_arr, Ref}) ->
    case arr_len_lookup(Ref) of
        [{_, 0, _}] ->
            undefined;
        [{_, Len, Flags}] ->
            LastIdx = Len - 1,
            Val = case arr_elems_take(Ref, LastIdx) of
                [{_, V}] -> V;
                [] -> undefined
            end,
            arr_len_insert(Ref, LastIdx, Flags),
            Val;
        [] ->
            undefined
    end.

array_replace_elems({ts_arr, Ref}, List) ->
    OldLen = arr_get_len(Ref),
    {Rows, NewLen} = list_to_arr_rows(List, Ref, 0, []),
    case Rows of
        [] -> ok;
        _ -> arr_elems_insert_rows(Ref, Rows)
    end,
    arr_delete_range(Ref, NewLen, OldLen),
    arr_set_len(Ref, NewLen),
    ok.

array_push_hole({ts_arr, Ref} = Arr) ->
    _ = arr_len_incr(Ref, 1),
    Arr.

array_push_spread({ts_arr, Ref} = Arr, Iterable) ->
    Iter = get_iterator(Iterable),
    Elems = collect_iterator(Iter, []),
    Len = arr_get_len(Ref),
    {Rows, Len2} = list_to_arr_rows(Elems, Ref, Len, []),
    case Rows of
        [] -> ok;
        _ -> arr_elems_insert_rows(Ref, Rows)
    end,
    arr_set_len(Ref, Len2),
    Arr.

array_to_list({ts_arr, {lref, Tab, Id}}) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, Len, _, Map} -> arr_map_to_list_loop(Map, Len - 1, []);
                {arr_slow, Len, _, Map, _} -> arr_map_to_list_loop(Map, Len - 1, []);
                _ -> []
            end;
        _ ->
            Len = arr_get_len({lref, Tab, Id}),
            arr_to_list_loop({lref, Tab, Id}, Len - 1, [])
    end;
array_to_list({ts_arr, Ref}) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ra(Ref) of
        {dense, _, Tuple} ->
            tuple_to_list(Tuple);
        {sparse, Len, Map} ->
            arr_map_to_list_loop(Map, Len - 1, []);
        undefined ->
            Len = arr_get_len(Ref),
            arr_to_list_loop(Ref, Len - 1, [])
    end;
array_to_list({ts_arr, Ref}) ->
    Len = arr_get_len(Ref),
    arr_to_list_loop(Ref, Len - 1, []);
array_to_list(L) when is_list(L) ->
    L.

arr_map_to_list_loop(_Map, I, Acc) when I < 0 ->
    Acc;
arr_map_to_list_loop(Map, I, Acc) ->
    arr_map_to_list_loop(Map, I - 1, [maps:get(I, Map, undefined) | Acc]).

arr_to_list_loop(_Ref, I, Acc) when I < 0 ->
    Acc;
arr_to_list_loop(Ref, I, Acc) ->
    Val = case arr_elems_lookup(Ref, I) of
        [{_, V}] -> V;
        [] -> undefined
    end,
    arr_to_list_loop(Ref, I - 1, [Val | Acc]).

array_len({ts_arr, Ref}) ->
    arr_get_len(Ref).

object_assign_spread(Target, undefined) -> Target;
object_assign_spread(Target, null) -> Target;
object_assign_spread({ts_obj, {lref, Tab, TId}} = Target, {ts_obj, SRef} = Src) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-TId) of
                #{type := obj, extensible := true, proto := TProto} = TEntry ->
                    case get_plain_writable_proto_chain(TProto) of
                        {ok, ProtoChain} ->
                            case get_heap_internal(SRef) of
                                #{type := obj, props := SProps} = SEntry ->
                                    Pairs = collect_own_enumerable_pairs(SEntry, SProps, Src),
                                    batch_merge_pdict_obj(TId, TEntry, Pairs, ProtoChain, Target);
                                _ ->
                                    object_assign_spread_generic(Target, Src)
                            end;
                        false ->
                            object_assign_spread_generic(Target, Src)
                    end;
                _ ->
                    object_assign_spread_generic(Target, Src)
            end;
        _ ->
            object_assign_spread_generic(Target, Src)
    end;
object_assign_spread(Target, {ts_obj, SRef} = Src) ->
    case get_heap_internal(SRef) of
        #{type := obj, props := SProps} = SEntry ->
            Pairs = collect_own_enumerable_pairs(SEntry, SProps, Src),
            lists:foreach(fun({K, V}) -> set_prop(Target, K, V) end, Pairs),
            Target;
        _ ->
            object_assign_spread_generic(Target, Src)
    end;
object_assign_spread(Target, Src) ->
    object_assign_spread_generic(Target, Src).

object_assign_spread_generic(Target, Src) ->
    Keys = own_enumerable_keys(Src) ++ own_enumerable_symbols(Src),
    lists:foreach(
        fun(K) ->
            Val = get_prop(Src, K),
            set_prop(Target, K, Val)
        end,
        Keys
    ),
    Target.

get_plain_writable_proto_chain(null) -> {ok, none};
get_plain_writable_proto_chain(undefined) -> {ok, none};
get_plain_writable_proto_chain({ts_obj, PRef} = Proto) when is_integer(PRef) ->
    case Proto =:= default_proto(object) of
        true ->
            case const_or_pt_pc(PRef) of
                ChainMap when is_map(ChainMap) -> {ok, ChainMap};
                _ -> false
            end;
        false ->
            false
    end;
get_plain_writable_proto_chain(_) ->
    false.

collect_own_enumerable_pairs(SEntry, SProps, Src) ->
    case SEntry of
        #{rorder := RevOrder} ->
            {StrKeys, SymKeys, HasIdx} = scan_rorder_enum_both(RevOrder, SProps, [], [], false),
            SortedStr = case HasIdx of
                true -> sort_js_own_keys(StrKeys);
                false -> StrKeys
            end,
            AllKeys = case SymKeys of
                [] -> SortedStr;
                _ -> SortedStr ++ SymKeys
            end,
            [{K, eval_desc_get(maps:get(K, SProps), Src)} || K <- AllKeys];
        _ ->
            Order = entry_order(SEntry),
            StrKeys = sort_js_own_keys([K || K <- Order, is_binary(K), is_desc_enumerable(maps:get(K, SProps))]),
            SymKeys = [K || K <- Order, is_tuple(K), element(1, K) =:= ts_sym, is_desc_enumerable(maps:get(K, SProps))],
            [{K, eval_desc_get(maps:get(K, SProps), Src)} || K <- StrKeys ++ SymKeys]
    end.

scan_rorder_enum_both([], _Props, StrAcc, SymAcc, HasIdx) ->
    {StrAcc, SymAcc, HasIdx};
scan_rorder_enum_both([K | Rest], Props, StrAcc, SymAcc, HasIdx) when is_binary(K) ->
    case maps:find(K, Props) of
        {ok, {v, _}} ->
            HasIdx1 = HasIdx orelse is_possible_array_index(K),
            scan_rorder_enum_both(Rest, Props, [K | StrAcc], SymAcc, HasIdx1);
        {ok, {desc, #{enumerable := true}}} ->
            HasIdx1 = HasIdx orelse is_possible_array_index(K),
            scan_rorder_enum_both(Rest, Props, [K | StrAcc], SymAcc, HasIdx1);
        _ ->
            scan_rorder_enum_both(Rest, Props, StrAcc, SymAcc, HasIdx)
    end;
scan_rorder_enum_both([K | Rest], Props, StrAcc, SymAcc, HasIdx)
  when is_tuple(K), element(1, K) =:= ts_sym ->
    case maps:find(K, Props) of
        {ok, {v, _}} ->
            scan_rorder_enum_both(Rest, Props, StrAcc, [K | SymAcc], HasIdx);
        {ok, {desc, #{enumerable := true}}} ->
            scan_rorder_enum_both(Rest, Props, StrAcc, [K | SymAcc], HasIdx);
        _ ->
            scan_rorder_enum_both(Rest, Props, StrAcc, SymAcc, HasIdx)
    end;
scan_rorder_enum_both([_ | Rest], Props, StrAcc, SymAcc, HasIdx) ->
    scan_rorder_enum_both(Rest, Props, StrAcc, SymAcc, HasIdx).

batch_merge_pdict_obj(_TId, _TEntry, [], _ProtoChain, Target) ->
    Target;
batch_merge_pdict_obj(TId, #{props := TProps, rorder := TRorder} = TEntry, Pairs, ProtoChain, Target) ->
    case batch_merge_pairs(Pairs, TProps, TRorder, ProtoChain) of
        {ok, NewProps, NewRorder} ->
            erlang:put(-TId, TEntry#{props := NewProps, rorder := NewRorder}),
            Target;
        fallback ->
            lists:foreach(fun({K, V}) -> set_prop(Target, K, V) end, Pairs),
            Target
    end;
batch_merge_pdict_obj(_TId, _TEntry, Pairs, _ProtoChain, Target) ->
    lists:foreach(fun({K, V}) -> set_prop(Target, K, V) end, Pairs),
    Target.

batch_merge_pairs([], Props, Rorder, _ProtoChain) ->
    {ok, Props, Rorder};
batch_merge_pairs([{<<"__proto__">>, _} | _], _Props, _Rorder, _ProtoChain) ->
    fallback;
batch_merge_pairs([{K, V} | Rest], Props, Rorder, ProtoChain) ->
    case maps:find(K, Props) of
        error ->
            case ProtoChain =/= none andalso is_map_key(K, ProtoChain) of
                true -> fallback;
                false -> batch_merge_pairs(Rest, Props#{K => {v, V}}, [K | Rorder], ProtoChain)
            end;
        {ok, {v, _}} ->
            batch_merge_pairs(Rest, Props#{K => {v, V}}, Rorder, ProtoChain);
        {ok, _Desc} ->
            fallback
    end.

is_possible_array_index(<<C, _/binary>>) when C >= $0, C =< $9 -> true;
is_possible_array_index(_) -> false.

object_rest(undefined, _Excluded) -> new_object();
object_rest(null, _Excluded) -> new_object();
object_rest(Src, ExcludedKeys) when is_list(ExcludedKeys) ->
    ExclSet = maps:from_list([{to_prop_key(K), true} || K <- ExcludedKeys]),
    Target = new_object(),
    Keys = own_enumerable_keys(Src) ++ own_enumerable_symbols(Src),
    lists:foreach(
        fun(K) ->
            case maps:is_key(K, ExclSet) of
                true -> ok;
                false -> set_prop(Target, K, get_prop(Src, K))
            end
        end,
        Keys
    ),
    Target.

array_rest(Iterable, StartIdx) when is_integer(StartIdx), StartIdx >= 0 ->
    Iter = get_iterator(Iterable),
    All = collect_iterator(Iter, []),
    Rest = drop_n(StartIdx, All),
    new_array(Rest).

drop_n(0, L) -> L;
drop_n(_, []) -> [];
drop_n(N, [_ | T]) -> drop_n(N - 1, T).

spread_args(Parts) when is_list(Parts) ->
    lists:flatmap(
        fun
            ({val, V}) -> [V];
            ({spread, Iterable}) ->
                Iter = get_iterator(Iterable),
                collect_iterator(Iter, [])
        end,
        Parts
    ).

collect_iterator(Iter, Acc) ->
    case iter_next(Iter) of
        {more, Val} -> collect_iterator(Iter, [Val | Acc]);
        done -> lists:reverse(Acc)
    end.

%%====================================================================
%% Property Access (get_prop, set_prop, del_prop, has_prop)
%%====================================================================

get_prop(Bin, <<"length">>) when is_binary(Bin) ->
    string_utf16_len(Bin);
get_prop({ts_obj, {lref, Tab, Id}} = Obj, Key)
  when is_binary(Key); (is_tuple(Key) andalso element(1, Key) =:= ts_sym) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{props := Props} = Entry ->
                    case maps:find(Key, Props) of
                        {ok, {v, Val}} -> Val;
                        {ok, Desc} -> eval_desc_get(Desc, Obj);
                        error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Obj)
                    end;
                _ ->
                    undefined
            end;
        _ ->
            case ets:lookup(sunbeam_rt:real_arena_tab(Tab), Id) of
                [{Id, #{props := Props} = Entry}] ->
                    case maps:find(Key, Props) of
                        {ok, {v, Val}} -> Val;
                        {ok, Desc} -> eval_desc_get(Desc, Obj);
                        error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Obj)
                    end;
                [] ->
                    undefined
            end
    end;
get_prop({ts_obj, Ref} = Obj, Key)
  when is_binary(Key); (is_tuple(Key) andalso element(1, Key) =:= ts_sym) ->
    get_obj_prop_ets(Obj, Ref, Key);
get_prop({ts_fn, {lref, _, _} = Ref} = Fn, Key)
  when is_binary(Key); (is_tuple(Key) andalso element(1, Key) =:= ts_sym) ->
    get_fn_prop_ets(Fn, Ref, Key);
get_prop({ts_fn, Ref} = Fn, Key)
  when is_binary(Key); (is_tuple(Key) andalso element(1, Key) =:= ts_sym) ->
    get_fn_prop_ets(Fn, Ref, Key);
get_prop({ts_fast_fn, _, _, _Name, Arity} = Fn, <<"length">>) ->
    case fast_fn_lookup_prop(Fn, <<"length">>, Fn) of
        {ok, V} -> V;
        error -> Arity
    end;
get_prop({ts_fast_fn, _, _, Name, _Arity} = Fn, <<"name">>) ->
    case fast_fn_lookup_prop(Fn, <<"name">>, Fn) of
        {ok, V} -> V;
        error -> Name
    end;
get_prop({ts_fast_fn, _, _, _, _} = Fn, Key) ->
    PropKey = to_prop_key(Key),
    case fast_fn_lookup_prop(Fn, PropKey, Fn) of
        {ok, V} -> V;
        error -> lookup_on_proto(fast_fn_proto(Fn), PropKey, Fn)
    end;
get_prop({ts_regexp, Ref}, <<"lastIndex">>) ->
    get_regexp_last_index(Ref);
get_prop({ts_arr, Ref}, <<"length">>) ->
    arr_get_len(Ref);
get_prop({ts_arr, Ref} = Arr, Idx) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE, is_integer(Idx), Idx >= 0 ->
    case const_or_pt_ra(Ref) of
        {dense, Len, Tuple} when Idx < Len ->
            element(Idx + 1, Tuple);
        {dense, _, _} ->
            lookup_on_proto(default_proto(array), integer_to_binary(Idx), Arr);
        {sparse, _, Map} ->
            case maps:find(Idx, Map) of
                {ok, Val} -> Val;
                error -> lookup_on_proto(default_proto(array), integer_to_binary(Idx), Arr)
            end;
        undefined ->
            case ets:lookup(sunbeam_arr_elems, {Ref, Idx}) of
                [{_, Val}] ->
                    Val;
                [] ->
                    case arr_len_lookup(Ref) of
                        [{_, _Len, 0}] ->
                            lookup_on_proto(default_proto(array), integer_to_binary(Idx), Arr);
                        _ ->
                            case get_heap_internal(Ref) of
                                undefined -> undefined;
                                Entry -> lookup_props_then_proto(Entry, integer_to_binary(Idx), Arr)
                            end
                    end
            end
    end;
get_prop({ts_arr, Ref} = Arr, Idx) when is_integer(Idx), Idx >= 0 ->
    case arr_elems_lookup(Ref, Idx) of
        [{_, Val}] ->
            Val;
        [] ->
            case arr_len_lookup(Ref) of
                [{_, _Len, 0}] ->
                    lookup_on_proto(default_proto(array), integer_to_binary(Idx), Arr);
                _ ->
                    case get_heap_internal(Ref) of
                        undefined -> undefined;
                        Entry -> lookup_props_then_proto(Entry, integer_to_binary(Idx), Arr)
                    end
            end
    end;
get_prop({ts_arr, Ref} = Arr, <<C, _/binary>> = Key) when C < $0 orelse C > $9 ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            lookup_on_proto(default_proto(array), Key, Arr);
        _ ->
            get_prop_with_receiver(Arr, Key, Arr)
    end;
get_prop({ts_buf, Ref}, <<"length">>) ->
    case sunbeam_rt:heap_lookup(Ref) of
        [{_, #{byte_length := BLen}}] -> BLen;
        [] -> undefined
    end;
get_prop({ts_buf, Ref}, <<"byteLength">>) ->
    case sunbeam_rt:heap_lookup(Ref) of
        [{_, #{byte_length := BLen}}] -> BLen;
        [] -> undefined
    end;
get_prop({ts_buf, Ref} = Buf, Idx) when is_integer(Idx), Idx >= 0 ->
    case sunbeam_rt:heap_lookup(Ref) of
        [{_, #{mutbuf := Res, byte_offset := Off, byte_length := BLen}}] when Idx < BLen ->
            sunbeam_nif:mutbuf_get_u8(Res, Off + Idx);
        [{_, #{bin := Bin, byte_offset := Off, byte_length := BLen}}] when Idx < BLen ->
            binary:at(Bin, Off + Idx);
        [{_, Entry}] ->
            lookup_props_then_proto(Entry, integer_to_binary(Idx), Buf);
        [] ->
            undefined
    end;
get_prop({ts_typed_arr, Ref}, <<"length">>) ->
    case sunbeam_rt:heap_lookup(Ref) of
        [{_, #{length := Len}}] -> Len;
        [] -> undefined
    end;
get_prop({ts_typed_arr, _} = TA, Idx) when is_integer(Idx), Idx >= 0 ->
    sunbeam_builtins:typed_array_get(TA, Idx);
get_prop(Obj, Key) ->
    get_prop_with_receiver(Obj, Key, Obj).

get_obj_prop_ets(Obj, Ref, Key) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case erlang:get(sunbeam_iso_g) of
        IsoG when is_pid(IsoG) ->
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    case ets:lookup_element(sunbeam_state, {iso_g, IsoG, Key}, 2, '$sunbeam_iso_miss') of
                        '$sunbeam_iso_miss' -> get_obj_prop_ets_real(Obj, Ref, Key);
                        {iso_desc, DM} -> eval_desc_get({desc, DM}, Obj);
                        IsoVal -> IsoVal
                    end;
                false ->
                    get_obj_prop_ets_real(Obj, Ref, Key)
            end;
        _ ->
            get_obj_prop_ets_real(Obj, Ref, Key)
    end;
get_obj_prop_ets(Obj, Ref, Key) ->
    get_obj_prop_split_or_heap(Obj, Ref, Key).

get_obj_prop_ets_real(Obj, Ref, Key) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            get_obj_prop_ets_ro(Obj, Ref, Key);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> OVal;
                _ -> get_obj_prop_ets_ro(Obj, Ref, Key)
            end
    end.

get_obj_prop_ets_ro(Obj, Ref, Key) ->
    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
        true ->
            case persistent_term:get({sunbeam_pt, global_snap}, undefined) of
                Snap when is_map(Snap) ->
                    case maps:find(Key, Snap) of
                        {ok, Val} -> Val;
                        error -> get_obj_prop_split_or_heap_ets(Obj, Ref, Key)
                    end;
                _ ->
                    get_obj_prop_split_or_heap_ets(Obj, Ref, Key)
            end;
        false ->
            case const_or_pt_ro(Ref) of
                {static, StaticMap, Entry} ->
                    case maps:find(Key, StaticMap) of
                        {ok, {fn, FnObj, _, _}} -> FnObj;
                        {ok, {v, Val}} -> Val;
                        error ->
                            case maps:find(Key, maps:get(props, Entry)) of
                                {ok, {v, Val}} -> Val;
                                {ok, Desc} -> eval_desc_get(Desc, Obj);
                                error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Obj)
                            end
                    end;
                {ro, #{props := Props} = Entry} ->
                    case maps:find(Key, Props) of
                        {ok, {v, Val}} -> Val;
                        {ok, Desc} -> eval_desc_get(Desc, Obj);
                        error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Obj)
                    end;
                undefined ->
                    get_obj_prop_split_or_heap_ets(Obj, Ref, Key)
            end
    end.

get_obj_prop_split_or_heap(Obj, Ref, Key) ->
    case erlang:get(sunbeam_overlay) of
        undefined ->
            get_obj_prop_split_or_heap_ets(Obj, Ref, Key);
        M ->
            case maps:find(Ref, M) of
                {ok, #{Key := OVal}} -> OVal;
                _ -> get_obj_prop_split_or_heap_ets(Obj, Ref, Key)
            end
    end.

get_obj_prop_split_or_heap_ets(Obj, Ref, Key) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    get_obj_prop_from_heap(Obj, Ref, Key);
                Proto ->
                    lookup_on_proto(Proto, Key, Obj)
            end;
        '$sunbeam_desc' ->
            get_obj_prop_from_heap(Obj, Ref, Key);
        {'$sunbeam_val_desc', Val} ->
            Val;
        Val ->
            Val
    end.

get_obj_prop_from_heap(Obj, Ref, Key) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{props := Props} = Entry}] ->
            case Entry of
                #{split_props := true} -> ok;
                _ when Ref >= ?POST_INIT_REF_BASE -> promote_split_props_on_read(Ref, Entry);
                #{mutable := true} -> promote_split_props_on_read(Ref, Entry);
                #{ro_promoted := true} -> ok;
                _ -> sunbeam_rt:promote_ro_obj(Ref, Entry)
            end,
            case maps:find(Key, Props) of
                {ok, {v, Val}} -> Val;
                {ok, Desc} -> eval_desc_get(Desc, Obj);
                error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Obj)
            end;
        [] ->
            undefined
    end.

get_fn_prop_ets(Fn, {lref, Tab, Id} = Ref, Key) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {fn_lite, Kind, CallSpec, Name, Arity} ->
                    case Key of
                        <<"length">> -> Arity;
                        <<"name">> -> Name;
                        <<"prototype">> when Kind =:= regular ->
                            Entry = materialize_fn_entry(Kind, CallSpec, Name, Arity),
                            get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                        _ ->
                            lookup_on_proto(default_proto(function), Key, Fn)
                    end;
                #{props := Props} = Entry ->
                    case Key of
                        <<"prototype">> ->
                            get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                        _ ->
                            case maps:find(Key, Props) of
                                {ok, {v, Val}} -> Val;
                                {ok, Desc} -> eval_desc_get(Desc, Fn);
                                error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Fn)
                            end
                    end;
                _ ->
                    undefined
            end;
        _ ->
            get_fn_prop_tab(Fn, Tab, Id, Ref, Key)
    end;
get_fn_prop_ets(Fn, Ref, Key) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ro(Ref) of
        {fn_lite, Kind, CallSpec, Name, Arity} ->
            case Key of
                <<"length">> -> Arity;
                <<"name">> -> Name;
                <<"prototype">> when Kind =:= regular ->
                    Entry0 = materialize_fn_entry(Kind, CallSpec, Name, Arity),
                    get_heap_prop(Fn, Ref, Entry0#{watched => true}, <<"prototype">>, Fn);
                _ ->
                    lookup_on_proto(default_proto(function), Key, Fn)
            end;
        {static, StaticMap, Entry} ->
            case maps:find(Key, StaticMap) of
                {ok, {fn, FnObj, _, _}} -> FnObj;
                {ok, {v, Val}} -> Val;
                error ->
                    case Key of
                        <<"prototype">> ->
                            get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                        _ ->
                            case maps:find(Key, maps:get(props, Entry)) of
                                {ok, {v, Val}} -> Val;
                                {ok, Desc} -> eval_desc_get(Desc, Fn);
                                error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Fn)
                            end
                    end
            end;
        {ro, #{props := Props} = Entry} ->
            case Key of
                <<"prototype">> ->
                    get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                _ ->
                    case maps:find(Key, Props) of
                        {ok, {v, Val}} -> Val;
                        {ok, Desc} -> eval_desc_get(Desc, Fn);
                        error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Fn)
                    end
            end;
        undefined ->
            get_fn_prop_split_or_heap(Fn, Ref, Key)
    end;
get_fn_prop_ets(Fn, Ref, Key) ->
    get_fn_prop_split_or_heap(Fn, Ref, Key).

get_fn_prop_split_or_heap(Fn, Ref, Key) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            case Key =/= <<"prototype">> of
                true ->
                    case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                        '$sunbeam_prop_miss' ->
                            get_fn_prop_tab(Fn, sunbeam_heap, Ref, Ref, Key);
                        Proto ->
                            lookup_on_proto(Proto, Key, Fn)
                    end;
                false ->
                    get_fn_prop_tab(Fn, sunbeam_heap, Ref, Ref, Key)
            end;
        '$sunbeam_desc' ->
            get_fn_prop_tab(Fn, sunbeam_heap, Ref, Ref, Key);
        {'$sunbeam_val_desc', Val} ->
            Val;
        Val ->
            Val
    end.

get_fn_prop_tab(Fn, Tab, KeyId, Ref, Key) ->
    case ets:lookup(sunbeam_rt:real_arena_tab(Tab), KeyId) of
        [{_, fn_lite, Kind, CallSpec, Name, Arity}] ->
            case Key of
                <<"length">> ->
                    if Tab =:= sunbeam_heap, is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
                           sunbeam_rt:promote_ro_fn_lite(Ref, Kind, CallSpec, Name, Arity);
                       true -> ok
                    end,
                    Arity;
                <<"name">> ->
                    if Tab =:= sunbeam_heap, is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
                           sunbeam_rt:promote_ro_fn_lite(Ref, Kind, CallSpec, Name, Arity);
                       true -> ok
                    end,
                    Name;
                <<"prototype">> when Kind =:= regular ->
                    Entry = materialize_fn_entry(Kind, CallSpec, Name, Arity),
                    get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                _ ->
                    if Tab =:= sunbeam_heap, is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
                           sunbeam_rt:promote_ro_fn_lite(Ref, Kind, CallSpec, Name, Arity);
                       true -> ok
                    end,
                    lookup_on_proto(default_proto(function), Key, Fn)
            end;
        [{_, #{props := Props} = Entry}] ->
            case Tab =:= sunbeam_heap andalso is_integer(Ref) of
                true ->
                    case Entry of
                        #{split_props := true} -> ok;
                        #{mutable := true} -> promote_split_props_on_read(Ref, Entry);
                        #{ro_promoted := true} -> ok;
                        _ when Ref < ?POST_INIT_REF_BASE -> sunbeam_rt:promote_ro_obj(Ref, Entry);
                        _ -> promote_split_props_on_read(Ref, Entry)
                    end;
                false ->
                    ok
            end,
            case Key of
                <<"prototype">> ->
                    get_heap_prop(Fn, Ref, Entry, <<"prototype">>, Fn);
                _ ->
                    case maps:find(Key, Props) of
                        {ok, {v, Val}} -> Val;
                        {ok, Desc} -> eval_desc_get(Desc, Fn);
                        error -> lookup_on_proto(maps:get(proto, Entry, undefined), Key, Fn)
                    end
            end;
        [] ->
            undefined
    end.

get_prop_with_receiver(undefined, Key, _Recv) ->
    KStr = key_to_err_str(Key),
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot read properties of undefined (reading '", KStr/binary, "')">>));
get_prop_with_receiver(null, Key, _Recv) ->
    KStr = key_to_err_str(Key),
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot read properties of null (reading '", KStr/binary, "')">>));
get_prop_with_receiver({ts_proxy, PRef}, Key, Recv) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'get' on a proxy that has been revoked">>));
        #{target := Target, handler := Handler} ->
            PropKey = to_prop_key(Key),
            case get_prop(Handler, <<"get">>) of
                undefined -> get_prop_with_receiver(Target, PropKey, Recv);
                null -> get_prop_with_receiver(Target, PropKey, Recv);
                Trap -> sunbeam_rt:call(Trap, Handler, [Target, PropKey, Recv])
            end
    end;
get_prop_with_receiver(Str, Key, Recv) when is_binary(Str) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> ->
            string_utf16_len(Str);
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    string_char_at(Str, Idx);
                false ->
                    lookup_on_proto(default_proto(string), PropKey, Recv)
            end
    end;
get_prop_with_receiver(Num, Key, Recv) when is_integer(Num); is_float(Num) ->
    lookup_on_proto(default_proto(number), to_prop_key(Key), Recv);
get_prop_with_receiver({ts_num, _}, Key, Recv) ->
    lookup_on_proto(default_proto(number), to_prop_key(Key), Recv);
get_prop_with_receiver(Bool, Key, Recv) when is_boolean(Bool) ->
    lookup_on_proto(default_proto(boolean), to_prop_key(Key), Recv);
get_prop_with_receiver({ts_sym, _Id, Desc}, Key, Recv) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"description">> -> Desc;
        _ -> lookup_on_proto(default_proto(symbol), PropKey, Recv)
    end;
get_prop_with_receiver({ts_bigint, _}, Key, Recv) ->
    lookup_on_proto(default_proto(bigint), to_prop_key(Key), Recv);
get_prop_with_receiver({ts_otp_tuple, Tuple} = Val, Key, Recv) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> ->
            tuple_size(Tuple);
        <<"toArray">> ->
            sunbeam_rt:make_native_fn(fun(_, _) ->
                new_array([sunbeam_otp:from_erlang(E) || E <- tuple_to_list(Tuple)])
            end, <<"toArray">>, 0);
        <<"toErlang">> ->
            sunbeam_rt:make_native_fn(fun(_, _) -> Val end, <<"toErlang">>, 0);
        <<"toString">> ->
            sunbeam_rt:make_native_fn(fun(_, _) ->
                iolist_to_binary(io_lib:format("~p", [Tuple]))
            end, <<"toString">>, 0);
        {ts_sym, iterator, _} ->
            sunbeam_rt:make_native_fn(fun(_, _) ->
                Arr = new_array([sunbeam_otp:from_erlang(E) || E <- tuple_to_list(Tuple)]),
                make_array_like_iterator(Arr)
            end, <<"values">>, 0);
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} when Idx < tuple_size(Tuple) ->
                    sunbeam_otp:from_erlang(element(Idx + 1, Tuple));
                {ok, _} ->
                    undefined;
                false ->
                    lookup_on_proto(default_proto(object), PropKey, Recv)
            end
    end;
get_prop_with_receiver({ts_otp_atom, Atom}, Key, Recv) ->
    Bin = atom_to_binary(Atom, utf8),
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"toString">> -> sunbeam_rt:make_native_fn(fun(_, _) -> Bin end, <<"toString">>, 0);
        <<"valueOf">> -> sunbeam_rt:make_native_fn(fun(_, _) -> Bin end, <<"valueOf">>, 0);
        <<"description">> -> Bin;
        _ -> get_prop_with_receiver(Bin, PropKey, Recv)
    end;
get_prop_with_receiver({ts_otp_bin, Bin}, Key, _Recv) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> -> byte_size(Bin);
        <<"byteLength">> -> byte_size(Bin);
        <<"toString">> -> sunbeam_rt:make_native_fn(fun(_, _) -> Bin end, <<"toString">>, 0);
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} when Idx < byte_size(Bin) -> binary:at(Bin, Idx);
                _ -> undefined
            end
    end;
get_prop_with_receiver({ts_fast_fn, _, _, Name, Arity} = Fn, Key, Recv) ->
    PropKey = to_prop_key(Key),
    case fast_fn_lookup_prop(Fn, PropKey, Recv) of
        {ok, V} -> V;
        error ->
            case PropKey of
                <<"length">> -> Arity;
                <<"name">> -> Name;
                _ -> lookup_on_proto(fast_fn_proto(Fn), PropKey, Recv)
            end
    end;
get_prop_with_receiver({Tag, Ref} = Obj, Key, Recv) when
    Tag =:= ts_obj; Tag =:= ts_arr; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_buf; Tag =:= ts_typed_arr; Tag =:= ts_map; Tag =:= ts_set;
    Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    PropKey = to_prop_key(Key),
    case Tag =:= ts_obj andalso is_integer(Ref) andalso erlang:get(sunbeam_iso_g) =/= undefined of
        true ->
            IsoG = erlang:get(sunbeam_iso_g),
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    case ets:lookup_element(sunbeam_state, {iso_g, IsoG, PropKey}, 2, '$sunbeam_iso_miss') of
                        '$sunbeam_iso_miss' ->
                            case get_heap_internal(Ref) of
                                undefined -> undefined;
                                Entry -> get_heap_prop(Obj, Ref, Entry, PropKey, Recv)
                            end;
                        {iso_desc, DM} ->
                            eval_desc_get({desc, DM}, Recv);
                        IsoVal ->
                            IsoVal
                    end;
                false ->
                    case get_heap_internal(Ref) of
                        undefined -> undefined;
                        Entry -> get_heap_prop(Obj, Ref, Entry, PropKey, Recv)
                    end
            end;
        false ->
            case get_heap_internal(Ref) of
                undefined ->
                    undefined;
                Entry ->
                    get_heap_prop(Obj, Ref, Entry, PropKey, Recv)
            end
    end;
get_prop_with_receiver(_Opaque, Key, Recv) ->
    %% Native pid(), reference(), port()
    lookup_on_proto(default_proto(object), to_prop_key(Key), Recv).

get_heap_prop({ts_arr, _}, Ref, Entry, PropKey, Recv) ->
    case PropKey of
        <<"length">> ->
            arr_get_len(Ref);
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    case arr_elems_lookup(Ref, Idx) of
                        [{_, Val}] -> Val;
                        [] -> lookup_props_then_proto(Entry, PropKey, Recv)
                    end;
                false ->
                    lookup_props_then_proto(Entry, PropKey, Recv)
            end
    end;
get_heap_prop({ts_fn, Ref} = FnObj, Ref, #{kind := Kind, props := Props} = Entry, <<"prototype">>, Recv) ->
    case maps:find(<<"prototype">>, Props) of
        {ok, Desc} ->
            eval_desc_get(Desc, Recv);
        error ->
            case Kind of
                regular ->
                    %% Lazily allocate .prototype for regular JS functions
                    ProtoObj = new_object(),
                    define_property(ProtoObj, <<"constructor">>, #{
                        value => FnObj, writable => true, enumerable => false, configurable => true
                    }),
                    NewProps = Props#{<<"prototype">> => {desc, #{
                        value => ProtoObj, writable => true, enumerable => false, configurable => false
                    }}},
                    sunbeam_rt:maybe_escape_for_target(Ref, ProtoObj),
                    put_heap_noscan(Ref, entry_add_key(Entry#{props => NewProps}, <<"prototype">>)),
                    ProtoObj;
                _ ->
                    lookup_on_proto(maps:get(proto, Entry, undefined), <<"prototype">>, Recv)
            end
    end;
get_heap_prop({ts_buf, _} = BufObj, _Ref, #{byte_offset := Off, byte_length := BLen} = Entry, PropKey, Recv) ->
    case PropKey of
        <<"byteLength">> -> BLen;
        <<"length">> -> BLen;
        <<"byteOffset">> -> Off;
        <<"buffer">> ->
            case maps:get(underlying, Entry, undefined) of
                undefined -> BufObj;
                URef -> {ts_buf, URef}
            end;
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} when Idx < BLen ->
                    case Entry of
                        #{mutbuf := Res} -> sunbeam_nif:mutbuf_get_u8(Res, Off + Idx);
                        #{bin := Bin} -> binary:at(Bin, Off + Idx)
                    end;
                _ ->
                    lookup_props_then_proto(Entry, PropKey, Recv)
            end
    end;
get_heap_prop({ts_typed_arr, _} = TAObj, _Ref, #{kind := Kind, buf_ref := BRef, byte_offset := Off, length := Len} = Entry, PropKey, Recv) ->
    Bpe = sunbeam_builtins:typed_array_bpe(Kind),
    case PropKey of
        <<"length">> -> Len;
        <<"byteLength">> -> Len * Bpe;
        <<"byteOffset">> -> Off;
        <<"BYTES_PER_ELEMENT">> -> Bpe;
        <<"buffer">> -> {ts_buf, BRef};
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} when Idx < Len ->
                    sunbeam_builtins:typed_array_get(TAObj, Idx);
                {ok, _} ->
                    undefined;
                false ->
                    lookup_props_then_proto(Entry, PropKey, Recv)
            end
    end;
get_heap_prop({ts_map, _}, _Ref, #{order := Ord} = Entry, <<"size">>, _Recv) ->
    case maps:get(weak, Entry, false) of
        true -> undefined;
        false -> length(Ord)
    end;
get_heap_prop({ts_set, _}, _Ref, #{order := Ord} = Entry, <<"size">>, _Recv) ->
    case maps:get(weak, Entry, false) of
        true -> undefined;
        false -> length(Ord)
    end;
get_heap_prop({ts_regexp, _}, Ref, #{pattern := Pat, flags := Flags} = Entry, PropKey, Recv) ->
    case PropKey of
        <<"source">> -> Pat;
        <<"flags">> -> Flags;
        <<"lastIndex">> -> get_regexp_last_index(Ref);
        <<"global">> -> binary:match(Flags, <<"g">>) =/= nomatch;
        <<"ignoreCase">> -> binary:match(Flags, <<"i">>) =/= nomatch;
        <<"multiline">> -> binary:match(Flags, <<"m">>) =/= nomatch;
        <<"dotAll">> -> binary:match(Flags, <<"s">>) =/= nomatch;
        <<"unicode">> -> binary:match(Flags, <<"u">>) =/= nomatch;
        <<"sticky">> -> binary:match(Flags, <<"y">>) =/= nomatch;
        _ -> lookup_props_then_proto(Entry, PropKey, Recv)
    end;
get_heap_prop(_Obj, _Ref, Entry, PropKey, Recv) ->
    lookup_props_then_proto(Entry, PropKey, Recv).

lookup_props_then_proto(#{props := Props} = Entry, PropKey, Recv) ->
    case maps:find(PropKey, Props) of
        {ok, Desc} ->
            eval_desc_get(Desc, Recv);
        error ->
            lookup_on_proto(maps:get(proto, Entry, undefined), PropKey, Recv)
    end.

lookup_on_proto(undefined, _PropKey, _Recv) -> undefined;
lookup_on_proto(null, _PropKey, _Recv) -> undefined;
lookup_on_proto({ts_proxy, _} = Proxy, PropKey, Recv) ->
    get_prop_with_receiver(Proxy, PropKey, Recv);
lookup_on_proto({Tag, ProtoRef} = Proto, PropKey, Recv)
  when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(ProtoRef), ProtoRef < ?POST_INIT_REF_BASE ->
    %% 1-BIF 0-ETS compiled const / persistent_term flattened prototype chain lookup!
    case const_or_pt_pc(ProtoRef) of
        undefined ->
            lookup_on_proto_ets(ProtoRef, Proto, PropKey, Recv);
        ChainMap ->
            lookup_in_chain_map(ChainMap, PropKey, Recv)
    end;
lookup_on_proto({Tag, ProtoRef} = Proto, PropKey, Recv)
  when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(ProtoRef) ->
    %% Post-init prototype: skip persistent_term/const, go straight to GC-swept ETS proto cache!
    lookup_on_proto_cache(ProtoRef, Proto, PropKey, Recv);
lookup_on_proto(Proto, PropKey, Recv) ->
    get_prop_with_receiver(Proto, PropKey, Recv).

lookup_in_chain_map(ChainMap, PropKey, Recv) ->
    case maps:find(PropKey, ChainMap) of
        {ok, {fn, FnObj, _, _}} -> FnObj;
        {ok, {ro_fn, FnObj, _, _}} -> FnObj;
        {ok, {v, Val}} -> Val;
        {ok, {ro_v, Val}} -> Val;
        {ok, {get, undefined}} -> undefined;
        {ok, {get, Getter}} -> sunbeam_rt:call0(Getter, Recv);
        {ok, {acc, undefined, _}} -> undefined;
        {ok, {acc, Getter, _}} -> sunbeam_rt:call0(Getter, Recv);
        error -> undefined
    end.

lookup_on_proto_ets({lref, _, _}, Proto, PropKey, Recv) ->
    get_prop_with_receiver(Proto, PropKey, Recv);
lookup_on_proto_ets(ProtoRef, Proto, PropKey, Recv) ->
    %% Try flattening into persistent_term first (1-BIF for all future calls across 6-level chains!)
    _ = sunbeam_rt:promote_proto(Proto),
    case persistent_term:get({sunbeam_pc, ProtoRef}, undefined) of
        undefined ->
            lookup_on_proto_cache(ProtoRef, Proto, PropKey, Recv);
        ChainMap ->
            lookup_in_chain_map(ChainMap, PropKey, Recv)
    end.

lookup_on_proto_cache(ProtoRef, Proto, PropKey, Recv) ->
    case lookup_proto_slot(ProtoRef, Proto, PropKey) of
        {fn, FnObj, _, _} -> FnObj;
        {ro_fn, FnObj, _, _} -> FnObj;
        {v, Val} -> Val;
        {ro_v, Val} -> Val;
        {acc, undefined, _} -> undefined;
        {acc, Getter, _} -> sunbeam_rt:call0(Getter, Recv);
        miss -> undefined;
        uncacheable -> get_prop_with_receiver(Proto, PropKey, Recv)
    end.

%% Unified bounded ETS prototype slot cache (handles post-init prototypes like ZodString.prototype
%% and unpromoted pre-init prototypes across lookup_on_proto, find_proto_desc, and method dispatch).
lookup_proto_slot(RootRef, RootProto, PropKey) when is_integer(RootRef) ->
    case ets:lookup_element(sunbeam_proto_cache, {RootRef, PropKey}, 2, '$sunbeam_pc_miss') of
        '$sunbeam_pc_miss' ->
            resolve_and_cache_proto_slot(RootRef, RootProto, PropKey);
        Slot ->
            Slot
    end;
lookup_proto_slot(_RootRef, _RootProto, _PropKey) ->
    uncacheable.

resolve_and_cache_proto_slot(RootRef, RootProto, PropKey) ->
    case walk_proto_chain_slot(RootProto, PropKey, []) of
        {found, Slot, VisitedRefs} ->
            cache_proto_slot(RootRef, PropKey, Slot, VisitedRefs),
            Slot;
        {miss, VisitedRefs} ->
            cache_proto_slot(RootRef, PropKey, miss, VisitedRefs),
            miss;
        uncacheable ->
            uncacheable
    end.

cache_proto_slot(RootRef, PropKey, Slot, VisitedRefs) ->
    case ets:info(sunbeam_proto_cache, size) of
        Sz when is_integer(Sz), Sz >= 32768 ->
            ets:delete_all_objects(sunbeam_proto_cache),
            ets:delete_all_objects(sunbeam_cached_protos);
        _ ->
            ok
    end,
    lists:foreach(
        fun(R) ->
            ets:insert(sunbeam_cached_protos, {R, true}),
            mark_watched(R)
        end,
        VisitedRefs
    ),
    ets:insert(sunbeam_proto_cache, {{RootRef, PropKey}, Slot}),
    ok.

classify_proto_slot(Val, Writable) ->
    case Val of
        {ts_fast_fn, FKind, DirectFun, _, _} ->
            case Writable of
                true -> {fn, Val, FKind, DirectFun};
                false -> {ro_fn, Val, FKind, DirectFun}
            end;
        {ts_fn, FRef} when is_integer(FRef) ->
            case sunbeam_rt:resolve_fn_call(FRef) of
                {ok, Kind, CallSpec} ->
                    case Writable of
                        true -> {fn, Val, Kind, CallSpec};
                        false -> {ro_fn, Val, Kind, CallSpec}
                    end;
                error ->
                    case Writable of
                        true -> {v, Val};
                        false -> {ro_v, Val}
                    end
            end;
        _ ->
            case Writable of
                true -> {v, Val};
                false -> {ro_v, Val}
            end
    end.

walk_proto_chain_slot(undefined, _PropKey, Visited) ->
    {miss, Visited};
walk_proto_chain_slot(null, _PropKey, Visited) ->
    {miss, Visited};
walk_proto_chain_slot({_, {lref, _, _}}, _PropKey, _Visited) ->
    uncacheable;
walk_proto_chain_slot({Tag, Ref}, PropKey, Visited) when Tag =:= ts_obj; Tag =:= ts_fn ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, fn_lite, Kind, _CallSpec, Name, Arity}] ->
            Visited1 = [Ref | Visited],
            case PropKey of
                <<"name">> -> {found, {ro_v, Name}, Visited1};
                <<"length">> -> {found, {ro_v, Arity}, Visited1};
                <<"prototype">> when Kind =:= regular -> uncacheable;
                _ -> walk_proto_chain_slot(default_proto(function), PropKey, Visited1)
            end;
        [{Ref, #{props := _} = RawEntry}] ->
            Entry = case RawEntry of
                #{split_props := true} -> hydrate_split_props(Ref, RawEntry);
                _ -> RawEntry
            end,
            Props = maps:get(props, Entry),
            Visited1 = [Ref | Visited],
            case maps:find(PropKey, Props) of
                {ok, {v, Val}} ->
                    {found, classify_proto_slot(Val, true), Visited1};
                {ok, {desc, DM}} ->
                    case maps:is_key(get, DM) orelse maps:is_key(set, DM) of
                        true ->
                            {found, {acc, maps:get(get, DM, undefined), maps:get(set, DM, undefined)}, Visited1};
                        false ->
                            Val = maps:get(value, DM, undefined),
                            Writable = maps:get(writable, DM, false),
                            {found, classify_proto_slot(Val, Writable), Visited1}
                    end;
                error ->
                    %% Do not cache lazy .prototype creation on regular functions
                    case Tag =:= ts_fn andalso PropKey =:= <<"prototype">> of
                        true -> uncacheable;
                        false -> walk_proto_chain_slot(maps:get(proto, Entry, undefined), PropKey, Visited1)
                    end
            end;
        [] ->
            {miss, Visited}
    end;
walk_proto_chain_slot(_, _PropKey, _Visited) ->
    uncacheable.

eval_desc_get({v, Val}, _Recv) -> Val;
eval_desc_get({desc, #{get := Getter}}, Recv) ->
    case Getter of
        undefined -> undefined;
        _ -> sunbeam_rt:call(Getter, Recv, [])
    end;
eval_desc_get({desc, #{value := Val}}, _Recv) -> Val;
eval_desc_get(_, _Recv) -> undefined.

%%--------------------------------------------------------------------
%% set_prop
%%--------------------------------------------------------------------

set_prop({ts_regexp, Ref}, <<"lastIndex">>, Val) ->
    set_regexp_last_index(Ref, Val);
set_prop({ts_obj, {lref, Tab, Id}} = Obj, Key, Val) when is_binary(Key) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{props := Props} = Entry ->
                    case maps:find(Key, Props) of
                        {ok, {v, _}} ->
                            erlang:put(-Id, Entry#{props => Props#{Key => {v, Val}}}),
                            Val;
                        _ ->
                            set_heap_prop(Obj, {lref, Tab, Id}, Entry, Key, Val, Obj)
                    end;
                _ ->
                    Val
            end;
        _ ->
            case ets:lookup(sunbeam_rt:real_arena_tab(Tab), Id) of
                [{Id, #{props := Props} = Entry}] ->
                    case maps:find(Key, Props) of
                        {ok, {v, _}} ->
                            sunbeam_rt:maybe_escape_val(Val),
                            ets:insert(sunbeam_rt:real_arena_tab(Tab), {Id, Entry#{props => Props#{Key => {v, Val}}}}),
                            Val;
                        _ ->
                            set_heap_prop(Obj, {lref, Tab, Id}, Entry, Key, Val, Obj)
                    end;
                [] ->
                    Val
            end
    end;
set_prop({ts_obj, Ref} = Obj, Key, Val) when is_binary(Key) ->
    case erlang:get(sunbeam_iso_g) of
        IsoG when is_pid(IsoG) ->
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    sunbeam_rt:maybe_escape_val(Val),
                    sunbeam_gc:barrier_ets_old(sunbeam_state, {iso_g, IsoG, Key}),
                    ets:insert(sunbeam_state, {{iso_g, IsoG, Key}, Val}),
                    sunbeam_gc:barrier(Val),
                    Val;
                false ->
                    set_prop_split_or_heap(Obj, Ref, Key, Val)
            end;
        _ ->
            set_prop_split_or_heap(Obj, Ref, Key, Val)
    end;
set_prop({ts_arr, Ref}, Idx, Val) when is_integer(Idx), Idx >= 0, Idx < 4294967295 ->
    case arr_len_lookup(Ref) of
        [{_, Len, 0}] ->
            arr_elems_put(Ref, Idx, Val),
            if Idx >= Len -> arr_len_insert(Ref, Idx + 1, 0); true -> ok end,
            Val;
        [{_, _Len, _Flags}] ->
            set_prop_with_receiver({ts_arr, Ref}, Idx, Val, {ts_arr, Ref});
        [] ->
            Val
    end;
set_prop({ts_buf, Ref}, Idx, Val) when is_integer(Idx), Idx >= 0 ->
    case sunbeam_rt:heap_lookup(Ref) of
        [{_, #{mutbuf := Res, byte_offset := Off, byte_length := BLen}}] when Idx < BLen ->
            ByteVal = (if is_integer(Val) -> Val; true -> to_int32(Val) end) band 16#FF,
            sunbeam_nif:mutbuf_set_u8(Res, Off + Idx, ByteVal),
            Val;
        [{_, #{bin := Bin, byte_offset := Off, byte_length := BLen} = Entry}] when Idx < BLen ->
            ByteVal = (if is_integer(Val) -> Val; true -> to_int32(Val) end) band 16#FF,
            Pos = Off + Idx,
            <<Pre:Pos/binary, _:8, Post/binary>> = Bin,
            NewBin = <<Pre/binary, ByteVal:8, Post/binary>>,
            sunbeam_rt:heap_insert(Ref, Entry#{bin => NewBin}),
            case maps:get(underlying, Entry, undefined) of
                undefined -> ok;
                URef ->
                    case sunbeam_rt:heap_lookup(URef) of
                        [{_, UEntry}] -> sunbeam_rt:heap_insert(URef, UEntry#{bin => NewBin});
                        [] -> ok
                    end
            end,
            Val;
        _ ->
            set_prop_with_receiver({ts_buf, Ref}, Idx, Val, {ts_buf, Ref})
    end;
set_prop({ts_typed_arr, _} = TA, Idx, Val) when is_integer(Idx), Idx >= 0 ->
    sunbeam_builtins:typed_array_set(TA, Idx, Val),
    Val;
set_prop({ts_fast_fn, _, _, _, _} = Fn, Key, Val) ->
    PropKey = to_prop_key(Key),
    fast_fn_set_prop(Fn, PropKey, Val, Fn),
    Val;
set_prop(Obj, Key, Val) ->
    set_prop_with_receiver(Obj, Key, Val, Obj).

set_prop_split_or_heap(Obj, Ref, Key, Val) ->
    case ets:lookup_element(sunbeam_props, {Ref, Key}, 2, '$sunbeam_prop_miss') of
        '$sunbeam_prop_miss' ->
            set_prop_global_heap(Obj, Ref, Key, Val);
        '$sunbeam_desc' ->
            set_prop_global_heap(Obj, Ref, Key, Val);
        {'$sunbeam_val_desc', _} ->
            set_prop_global_heap(Obj, Ref, Key, Val);
        OldVal ->
            case sunbeam_rt:try_overlay_obj_prop(Ref, Key, Val) of
                true ->
                    Val;
                false ->
                    sunbeam_rt:overlay_del_obj(Ref, Key),
                    case OldVal =:= Val andalso (not is_float(Val)) of
                        true ->
                            Val;
                        false ->
                            sunbeam_rt:maybe_defer_escape_obj(Ref, Key, Val),
                            sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, Key}),
                            ets:insert(sunbeam_props, {{Ref, Key}, Val}),
                            sunbeam_gc:barrier_write(Ref, Val),
                            Val
                    end
            end
    end.

set_prop_global_heap(Obj, Ref, Key, Val) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, #{props := Props} = Entry}] ->
            case maps:find(Key, Props) of
                {ok, {v, _}} ->
                    CanOverlay = (not maps:is_key(watched, Entry))
                        andalso (not maps:get(frozen, Entry, false))
                        andalso (not maps:get(sealed, Entry, false))
                        andalso (maps:get(type, Entry, obj) =:= obj),
                    case CanOverlay andalso sunbeam_rt:try_overlay_obj_prop(Ref, Key, Val) of
                        true ->
                            Val;
                        false ->
                            sunbeam_rt:overlay_del_obj(Ref, Key),
                            sunbeam_rt:maybe_defer_escape_obj(Ref, Key, Val),
                            Updated = Entry#{props => Props#{Key => {v, Val}}},
                            FinalEntry = case Entry of
                                #{watched := true} ->
                                    invalidate_prop_write(Ref, Key),
                                    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                                        true -> Updated#{mutable => true};
                                        false -> promote_split_props(Ref, strip_watched_mark_mutable(Updated))
                                    end;
                                #{split_props := true} ->
                                    ets:insert(sunbeam_props, {{Ref, Key}, Val}),
                                    Updated;
                                #{mutable := true} ->
                                    promote_split_props(Ref, Updated);
                                _ ->
                                    case is_post_init_mut(Ref) of
                                        false ->
                                            Updated;
                                        true ->
                                            sunbeam_rt:invalidate_promoted_ro_obj(Ref),
                                            promote_split_props(Ref, Updated#{mutable => true})
                                    end
                            end,
                            sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
                            ets:insert(sunbeam_heap, {Ref, FinalEntry}),
                            sunbeam_gc:barrier_write(Ref, Val),
                            Val
                    end;
                _ ->
                    set_heap_prop(Obj, Ref, Entry, Key, Val, Obj)
            end;
        [] ->
            Val
    end.

set_prop_with_receiver(undefined, Key, _Val, _Recv) ->
    KStr = key_to_err_str(Key),
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot set properties of undefined (setting '", KStr/binary, "')">>));
set_prop_with_receiver(null, Key, _Val, _Recv) ->
    KStr = key_to_err_str(Key),
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot set properties of null (setting '", KStr/binary, "')">>));
set_prop_with_receiver({ts_proxy, PRef}, Key, Val, Recv) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'set' on a proxy that has been revoked">>));
        #{target := Target, handler := Handler} ->
            PropKey = to_prop_key(Key),
            case get_prop(Handler, <<"set">>) of
                undefined -> set_prop_with_receiver(Target, PropKey, Val, Recv);
                null -> set_prop_with_receiver(Target, PropKey, Val, Recv);
                Trap ->
                    _ = sunbeam_rt:call(Trap, Handler, [Target, PropKey, Val, Recv]),
                    Val
            end
    end;
set_prop_with_receiver({ts_arr, Ref} = Arr, Key, Val, Recv) ->
    PropKey = to_prop_key(Key),
    Len = arr_get_len(Ref),
    Entry = get_heap_for_write(Ref),
    case PropKey of
        <<"length">> ->
            case maps:get(frozen, Entry, false) of
                true -> Val;
                false ->
                    NewLen = to_uint32(Val),
                    if NewLen < Len -> arr_delete_range(Ref, NewLen, Len); true -> ok end,
                    arr_set_len(Ref, NewLen),
                    Val
            end;
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    case maps:is_key(PropKey, maps:get(props, Entry)) of
                        true ->
                            set_heap_prop(Arr, Ref, Entry, PropKey, Val, Recv);
                        false ->
                            case maps:get(frozen, Entry, false) of
                                true -> Val;
                                false ->
                                    case maps:get(extensible, Entry, true) of
                                        false ->
                                            case arr_elems_member(Ref, Idx) of
                                                true ->
                                                    arr_elems_put(Ref, Idx, Val),
                                                    Val;
                                                false -> Val
                                            end;
                                        true ->
                                            arr_elems_put(Ref, Idx, Val),
                                            if Idx >= Len -> arr_set_len(Ref, Idx + 1); true -> ok end,
                                            Val
                                    end
                            end
                    end;
                false ->
                    mark_arr_slow(Ref),
                    set_heap_prop(Arr, Ref, Entry, PropKey, Val, Recv)
            end
    end;
set_prop_with_receiver({ts_typed_arr, _} = TAObj, Key, Val, Recv) ->
    PropKey = to_prop_key(Key),
    case is_array_index(PropKey) of
        {ok, Idx} ->
            sunbeam_builtins:typed_array_set(TAObj, Idx, Val),
            Val;
        false ->
            Ref = heap_ref(TAObj),
            set_heap_prop(TAObj, Ref, get_heap_for_write(Ref), PropKey, Val, Recv)
    end;
set_prop_with_receiver({ts_buf, Ref} = BufObj, Key, Val, Recv) ->
    PropKey = to_prop_key(Key),
    Entry = #{byte_offset := Off, byte_length := BLen} = get_heap_for_write(Ref),
    case is_array_index(PropKey) of
        {ok, Idx} when Idx < BLen ->
            ByteVal = (if is_integer(Val) -> Val; true -> to_int32(Val) end) band 16#FF,
            case Entry of
                #{mutbuf := Res} ->
                    sunbeam_nif:mutbuf_set_u8(Res, Off + Idx, ByteVal),
                    Val;
                #{bin := Bin} ->
                    Pos = Off + Idx,
                    <<Pre:Pos/binary, _:8, Post/binary>> = Bin,
                    NewBin = <<Pre/binary, ByteVal:8, Post/binary>>,
                    sunbeam_rt:heap_insert(Ref, Entry#{bin => NewBin}),
                    case maps:get(underlying, Entry, undefined) of
                        undefined -> ok;
                        URef ->
                            UEntry = get_heap_internal(URef),
                            sunbeam_rt:heap_insert(URef, UEntry#{bin => NewBin})
                    end,
                    Val
            end;
        _ ->
            set_heap_prop(BufObj, Ref, Entry, PropKey, Val, Recv)
    end;
set_prop_with_receiver({ts_regexp, Ref} = ReObj, Key, Val, Recv) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"lastIndex">> ->
            set_regexp_last_index(Ref, Val);
        _ ->
            Entry = get_heap_for_write(Ref),
            set_heap_prop(ReObj, Ref, Entry, PropKey, Val, Recv)
    end;
set_prop_with_receiver({Tag, Ref} = Obj, Key, Val, Recv) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise; Tag =:= ts_map;
    Tag =:= ts_set; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    PropKey = to_prop_key(Key),
    case Tag =:= ts_obj andalso is_integer(Ref) andalso erlang:get(sunbeam_iso_g) =/= undefined of
        true ->
            IsoG = erlang:get(sunbeam_iso_g),
            case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                true ->
                    sunbeam_rt:maybe_escape_val(Val),
                    sunbeam_gc:barrier_ets_old(sunbeam_state, {iso_g, IsoG, PropKey}),
                    ets:insert(sunbeam_state, {{iso_g, IsoG, PropKey}, Val}),
                    sunbeam_gc:barrier(Val),
                    Val;
                false ->
                    case get_heap_for_write(Ref) of
                        undefined -> Val;
                        Entry -> set_heap_prop(Obj, Ref, Entry, PropKey, Val, Recv)
                    end
            end;
        false ->
            case get_heap_for_write(Ref) of
                undefined -> Val;
                Entry -> set_heap_prop(Obj, Ref, Entry, PropKey, Val, Recv)
            end
    end;
set_prop_with_receiver({ts_fast_fn, _, _, _, _} = Fn, Key, Val, Recv) ->
    fast_fn_set_prop(Fn, to_prop_key(Key), Val, Recv),
    Val;
set_prop_with_receiver(_Prim, _Key, Val, _Recv) ->
    Val.

set_heap_prop(Obj, Ref, #{props := Props, extensible := Ext} = Entry, PropKey, Val, Recv) ->
    case maps:find(PropKey, Props) of
        {ok, {v, _}} ->
            case Recv =:= Obj of
                true ->
                    CanOverlay = is_integer(Ref)
                        andalso (not maps:is_key(watched, Entry))
                        andalso (not maps:get(frozen, Entry, false))
                        andalso (not maps:get(sealed, Entry, false))
                        andalso (maps:get(type, Entry, obj) =:= obj),
                    case CanOverlay andalso sunbeam_rt:try_overlay_obj_prop(Ref, PropKey, Val) of
                        true ->
                            Val;
                        false ->
                            if is_integer(Ref) -> sunbeam_rt:overlay_del_obj(Ref, PropKey); true -> ok end,
                            case Entry of
                                #{split_props := true} when is_integer(Ref) ->
                                    sunbeam_rt:maybe_defer_escape_obj(Ref, PropKey, Val),
                                    sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
                                    ets:insert(sunbeam_props, {{Ref, PropKey}, Val}),
                                    sunbeam_gc:barrier_write(Ref, Val),
                                    Val;
                                _ ->
                                    sunbeam_rt:maybe_defer_escape_obj(Ref, PropKey, Val),
                                    put_heap_prop_write(Ref, Entry#{props => Props#{PropKey => {v, Val}}}, PropKey),
                                    Val
                            end
                    end;
                false ->
                    set_own_on_receiver(Recv, PropKey, Val)
            end;
        {ok, {desc, #{set := Setter}}} ->
            case Setter of
                undefined -> Val;
                _ ->
                    sunbeam_rt:call(Setter, Recv, [Val]),
                    Val
            end;
        {ok, {desc, #{writable := false}}} ->
            Val;
        {ok, {desc, DescMap}} ->
            case Recv =:= Obj of
                true ->
                    sunbeam_rt:maybe_defer_escape_obj(Ref, PropKey, Val),
                    case Entry of
                        #{split_props := true} when is_integer(Ref) ->
                            sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
                            ets:insert(sunbeam_props, {{Ref, PropKey}, {'$sunbeam_val_desc', Val}}),
                            sunbeam_gc:barrier_write(Ref, Val);
                        _ -> ok
                    end,
                    put_heap_prop_write(Ref, Entry#{props => Props#{PropKey => {desc, DescMap#{value => Val}}}}, PropKey),
                    Val;
                false ->
                    set_own_on_receiver(Recv, PropKey, Val)
            end;
        error ->
            %% Check prototype chain for a setter or non-writable property
            case find_proto_desc(maps:get(proto, Entry, undefined), PropKey) of
                {ok, {desc, #{set := Setter}}} ->
                    case Setter of
                        undefined -> Val;
                        _ ->
                            sunbeam_rt:call(Setter, Recv, [Val]),
                            Val
                    end;
                {ok, {desc, #{writable := false}}} ->
                    Val;
                _ ->
                    case Recv =:= Obj of
                        true ->
                            case Ext of
                                false -> Val;
                                true ->
                                    Updated = case Entry of
                                        #{rorder := RevOrder} ->
                                            Entry#{
                                                props := Props#{PropKey => {v, Val}},
                                                rorder := [PropKey | RevOrder]
                                            };
                                        _ ->
                                            E1 = Entry#{props => Props#{PropKey => {v, Val}}},
                                            case is_collection_entry(Entry) of
                                                true -> E1;
                                                false -> entry_add_key(E1, PropKey)
                                            end
                                    end,
                                    case Ref of
                                        {lref, Tab, Id} ->
                                            case erlang:get(sunbeam_arena_pdict) of
                                                Tab ->
                                                    put_arena_pdict_entry(Id, Updated);
                                                _ ->
                                                    sunbeam_rt:maybe_escape_val(Val),
                                                    RealTab = sunbeam_rt:real_arena_tab(Tab),
                                                    sunbeam_gc:barrier_ets_old(RealTab, Id),
                                                    ets:insert(RealTab, {Id, Updated}),
                                                    sunbeam_gc:barrier(Val)
                                            end;
                                        _ ->
                                            sunbeam_rt:maybe_defer_escape_obj(Ref, PropKey, Val),
                                            sunbeam_gc:barrier_ets_old(sunbeam_heap, Ref),
                                            FinalEntry = case Entry of
                                                #{watched := true} ->
                                                    invalidate_prop_write(Ref, PropKey),
                                                    case Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1) of
                                                        true -> Updated#{mutable => true};
                                                        false -> promote_split_props(Ref, strip_watched_mark_mutable(Updated))
                                                    end;
                                                #{split_props := true} ->
                                                    ets:insert(sunbeam_props, {{Ref, PropKey}, Val}),
                                                    Updated;
                                                #{mutable := true} ->
                                                    promote_split_props(Ref, Updated);
                                                _ ->
                                                    case is_post_init_mut(Ref) of
                                                        false ->
                                                            Updated;
                                                        true ->
                                                            sunbeam_rt:invalidate_promoted_ro_obj(Ref),
                                                            promote_split_props(Ref, Updated#{mutable => true})
                                                    end
                                            end,
                                            ets:insert(sunbeam_heap, {Ref, FinalEntry}),
                                            sunbeam_gc:barrier_write(Ref, Val)
                                    end,
                                    Val
                            end;
                        false ->
                            set_own_on_receiver(Recv, PropKey, Val)
                    end
            end
    end.

%% Fast bulk plain data property update for arena objects (1 pdict get + 1 pdict put).
%% Falls back cleanly to set_prop/3 for escaped/global/watched/frozen/sealed/accessor objects.
set_props_fast({ts_obj, {lref, Tab, Id}} = Obj, PropsMap) when is_map(PropsMap) ->
    case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                #{type := obj, props := Props0, extensible := true} = Entry
                  when not is_map_key(watched, Entry),
                       not is_map_key(frozen, Entry),
                       not is_map_key(sealed, Entry) ->
                    case Entry of
                        #{rorder := RevOrder0} ->
                            case merge_fast_props_rev(maps:next(maps:iterator(PropsMap)), Props0, RevOrder0) of
                                {ok, Props1, RevOrder1} ->
                                    erlang:put(-Id, Entry#{props := Props1, rorder := RevOrder1}),
                                    ok;
                                slow ->
                                    set_props_slow(Obj, PropsMap)
                            end;
                        #{order := Order0} ->
                            case merge_fast_props_rev(maps:next(maps:iterator(PropsMap)), Props0, []) of
                                {ok, Props1, []} ->
                                    erlang:put(-Id, Entry#{props := Props1}),
                                    ok;
                                {ok, Props1, NewRev} ->
                                    RevOrder1 = NewRev ++ lists:reverse(Order0),
                                    erlang:put(-Id, maps:remove(order, Entry#{props := Props1, rorder => RevOrder1})),
                                    ok;
                                slow ->
                                    set_props_slow(Obj, PropsMap)
                            end;
                        _ ->
                            set_props_slow(Obj, PropsMap)
                    end;
                _ ->
                    set_props_slow(Obj, PropsMap)
            end;
        _ ->
            set_props_slow(Obj, PropsMap)
    end;
set_props_fast(Obj, PropsMap) when is_map(PropsMap) ->
    set_props_slow(Obj, PropsMap).

merge_fast_props_rev(none, Props, RevOrder) ->
    {ok, Props, RevOrder};
merge_fast_props_rev({K, V, Iter}, Props, RevOrder) when is_binary(K) ->
    case maps:find(K, Props) of
        error ->
            merge_fast_props_rev(maps:next(Iter), Props#{K => {v, V}}, [K | RevOrder]);
        {ok, {v, _}} ->
            merge_fast_props_rev(maps:next(Iter), Props#{K => {v, V}}, RevOrder);
        {ok, _Desc} ->
            slow
    end;
merge_fast_props_rev(_, _Props, _RevOrder) ->
    slow.

set_props_slow(Obj, PropsMap) ->
    maps:foreach(fun(K, V) -> set_prop(Obj, K, V) end, PropsMap),
    ok.

set_own_on_receiver({ts_proxy, PRef}, PropKey, Val) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'defineProperty' on a proxy that has been revoked">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"defineProperty">>) of
                undefined -> set_own_on_receiver(Target, PropKey, Val);
                null -> set_own_on_receiver(Target, PropKey, Val);
                Trap ->
                    DescObj = desc_map_to_js(#{value => Val, writable => true, enumerable => true, configurable => true}),
                    _ = sunbeam_rt:call(Trap, Handler, [Target, PropKey, DescObj]),
                    Val
            end
    end;
set_own_on_receiver(Recv, PropKey, Val) ->
    case is_object_like(Recv) of
        false -> Val;
        true ->
            RRef = heap_ref(Recv),
            case get_heap_for_write(RRef) of
                #{props := RProps, extensible := RExt} = REntry ->
                    case maps:find(PropKey, RProps) of
                        {ok, {v, _}} ->
                            case REntry of
                                #{split_props := true} when is_integer(RRef) ->
                                    sunbeam_rt:maybe_escape_val(Val),
                                    sunbeam_gc:barrier_ets_old(sunbeam_props, {RRef, PropKey}),
                                    ets:insert(sunbeam_props, {{RRef, PropKey}, Val}),
                                    sunbeam_gc:barrier_write(RRef, Val),
                                    Val;
                                _ ->
                                    sunbeam_rt:maybe_escape_for_target(RRef, Val),
                                    put_heap_noscan(RRef, REntry#{props => RProps#{PropKey => {v, Val}}}),
                                    Val
                            end;
                        {ok, {desc, #{writable := true} = DM}} ->
                            sunbeam_rt:maybe_escape_for_target(RRef, Val),
                            case REntry of
                                #{split_props := true} when is_integer(RRef) ->
                                    sunbeam_gc:barrier_ets_old(sunbeam_props, {RRef, PropKey}),
                                    ets:insert(sunbeam_props, {{RRef, PropKey}, {'$sunbeam_val_desc', Val}}),
                                    sunbeam_gc:barrier_write(RRef, Val);
                                _ -> ok
                            end,
                            put_heap_noscan(RRef, REntry#{props => RProps#{PropKey => {desc, DM#{value => Val}}}}),
                            Val;
                        {ok, _} ->
                            Val;
                        error when RExt ->
                            sunbeam_rt:maybe_escape_for_target(RRef, Val),
                            case REntry of
                                #{split_props := true} when is_integer(RRef) ->
                                    ets:insert(sunbeam_props, {{RRef, PropKey}, Val});
                                _ -> ok
                            end,
                            UpdatedR = case is_collection_entry(REntry) of
                                true -> REntry#{props => RProps#{PropKey => {v, Val}}};
                                false -> entry_add_key(REntry#{props => RProps#{PropKey => {v, Val}}}, PropKey)
                            end,
                            put_heap_noscan(RRef, UpdatedR),
                            Val;
                        error ->
                            Val
                    end;
                _ ->
                    Val
            end
    end.

find_proto_desc(undefined, _PropKey) -> not_found;
find_proto_desc(null, _PropKey) -> not_found;
find_proto_desc({Tag, Ref} = Proto, PropKey)
  when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_pc(Ref) of
        undefined ->
            _ = sunbeam_rt:promote_proto(Proto),
            case persistent_term:get({sunbeam_pc, Ref}, undefined) of
                undefined -> find_proto_desc_cache(Ref, Proto, PropKey);
                ChainMap -> find_proto_desc_in_chain(ChainMap, PropKey)
            end;
        ChainMap ->
            find_proto_desc_in_chain(ChainMap, PropKey)
    end;
find_proto_desc({Tag, Ref} = Proto, PropKey)
  when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(Ref) ->
    find_proto_desc_cache(Ref, Proto, PropKey);
find_proto_desc({_, Ref}, PropKey) ->
    find_proto_desc_ets(Ref, PropKey);
find_proto_desc(_, _) -> not_found.

find_proto_desc_cache(Ref, Proto, PropKey) ->
    case lookup_proto_slot(Ref, Proto, PropKey) of
        miss -> not_found;
        {v, _} -> not_found;
        {fn, _, _, _} -> not_found;
        {acc, _G, Setter} -> {ok, {desc, #{set => Setter}}};
        {ro_v, _} -> {ok, {desc, #{writable => false}}};
        {ro_fn, _, _, _} -> {ok, {desc, #{writable => false}}};
        uncacheable -> find_proto_desc_ets(Ref, PropKey)
    end.

find_proto_desc_in_chain(ChainMap, PropKey) ->
    case maps:find(PropKey, ChainMap) of
        error -> not_found;
        {ok, {v, _}} -> not_found;
        {ok, {fn, _, _, _}} -> not_found;
        {ok, {acc, _G, Setter}} -> {ok, {desc, #{set => Setter}}};
        {ok, {get, _G}} -> {ok, {desc, #{set => undefined}}};
        {ok, {ro_v, _}} -> {ok, {desc, #{writable => false}}};
        {ok, {ro_fn, _, _, _}} -> {ok, {desc, #{writable => false}}}
    end.

find_proto_desc_ets(Ref, PropKey) ->
    case get_heap_internal(Ref) of
        undefined -> not_found;
        #{props := Props, proto := NextProto} ->
            case maps:find(PropKey, Props) of
                {ok, Desc} -> {ok, Desc};
                error -> find_proto_desc(NextProto, PropKey)
            end
    end.

%%--------------------------------------------------------------------
%% del_prop & has_prop
%%--------------------------------------------------------------------

del_prop({ts_proxy, PRef}, Key) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'deleteProperty' on a revoked proxy">>));
        #{target := Target, handler := Handler} ->
            PropKey = to_prop_key(Key),
            case get_prop(Handler, <<"deleteProperty">>) of
                undefined -> del_prop(Target, PropKey);
                null -> del_prop(Target, PropKey);
                Trap -> to_bool(sunbeam_rt:call(Trap, Handler, [Target, PropKey]))
            end
    end;
del_prop({ts_arr, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> -> false;
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    case arr_len_lookup(Ref) of
                        [{_, _Len, 0}] ->
                            arr_elems_del(Ref, Idx),
                            true;
                        _ ->
                            Entry = get_heap_for_write(Ref),
                            case maps:get(sealed, Entry, false) orelse maps:get(frozen, Entry, false) of
                                true ->
                                    case arr_elems_member(Ref, Idx) of
                                        true -> false;
                                        false -> del_heap_prop(Ref, Entry, PropKey)
                                    end;
                                false ->
                                    arr_elems_del(Ref, Idx),
                                    del_heap_prop(Ref, Entry, PropKey)
                            end
                    end;
                false ->
                    del_heap_prop(Ref, get_heap_for_write(Ref), PropKey)
            end
    end;
del_prop({ts_fast_fn, _, _, _, _} = Fn, Key) ->
    fast_fn_del_prop(Fn, to_prop_key(Key));
del_prop({Tag, Ref}, Key) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise; Tag =:= ts_buf;
    Tag =:= ts_typed_arr; Tag =:= ts_map; Tag =:= ts_set; Tag =:= ts_regexp;
    Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    PropKey = to_prop_key(Key),
    case get_heap_for_write(Ref) of
        undefined -> true;
        Entry -> del_heap_prop(Ref, Entry, PropKey)
    end;
del_prop(_, _) ->
    true.

del_heap_prop(Ref, #{props := Props} = Entry, PropKey) ->
    case maps:find(PropKey, Props) of
        error -> true;
        {ok, {desc, #{configurable := false}}} -> false;
        {ok, _} ->
            if is_integer(Ref) -> sunbeam_rt:overlay_del_obj(Ref, PropKey); true -> ok end,
            case Entry of
                #{split_props := true} when is_integer(Ref) ->
                    sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, PropKey}),
                    ets:delete(sunbeam_props, {Ref, PropKey});
                _ -> ok
            end,
            Entry1 = Entry#{props => maps:remove(PropKey, Props)},
            Entry2 = case is_collection_entry(Entry) of
                true -> Entry1;
                false -> entry_del_key(Entry1, PropKey)
            end,
            put_heap_noscan(Ref, Entry2),
            true
    end.

is_collection_entry(#{type := map}) -> true;
is_collection_entry(#{type := set}) -> true;
is_collection_entry(_) -> false.

%% Note ABI.md §7.2: has_prop(Key :: JsVal, Obj :: JsVal) -> boolean()
has_prop(Key, {ts_proxy, PRef}) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot perform 'has' on a revoked proxy">>));
        #{target := Target, handler := Handler} ->
            PropKey = to_prop_key(Key),
            case get_prop(Handler, <<"has">>) of
                undefined -> has_prop(PropKey, Target);
                null -> has_prop(PropKey, Target);
                Trap -> to_bool(sunbeam_rt:call(Trap, Handler, [Target, PropKey]))
            end
    end;
has_prop(Key, Obj) ->
    case is_object_like(Obj) of
        false ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot use 'in' operator to search in non-object">>));
        true ->
            has_prop_chain(to_prop_key(Key), Obj)
    end.

has_prop_chain(_PropKey, undefined) -> false;
has_prop_chain(_PropKey, null) -> false;
has_prop_chain(PropKey, {ts_obj, Ref} = Obj) when is_integer(Ref) ->
    case ets:member(sunbeam_props, {Ref, PropKey}) of
        true ->
            true;
        false ->
            case ets:lookup_element(sunbeam_props, {Ref, '$proto'}, 2, '$sunbeam_prop_miss') of
                '$sunbeam_prop_miss' ->
                    case get_heap_internal(Ref) of
                        #{props := Props, proto := Proto} ->
                            case maps:is_key(PropKey, Props) of
                                true -> true;
                                false -> has_prop_on_proto(PropKey, Proto)
                            end;
                        _ ->
                            has_prop_on_proto(PropKey, get_proto(Obj))
                    end;
                Proto ->
                    has_prop_on_proto(PropKey, Proto)
            end
    end;
has_prop_chain(PropKey, {ts_obj, Ref} = Obj) ->
    case get_heap_internal(Ref) of
        #{props := Props, proto := Proto} ->
            case maps:is_key(PropKey, Props) of
                true -> true;
                false -> has_prop_on_proto(PropKey, Proto)
            end;
        _ ->
            has_prop_on_proto(PropKey, get_proto(Obj))
    end;
has_prop_chain(PropKey, Obj) ->
    case has_own_prop(Obj, PropKey) of
        true -> true;
        false -> has_prop_on_proto(PropKey, get_proto(Obj))
    end.

has_prop_on_proto(_PropKey, undefined) -> false;
has_prop_on_proto(_PropKey, null) -> false;
has_prop_on_proto(PropKey, {Tag, PRef} = Proto) when (Tag =:= ts_obj orelse Tag =:= ts_fn), is_integer(PRef) ->
    case persistent_term:get({sunbeam_pc, PRef}, undefined) of
        undefined ->
            has_prop_chain(PropKey, Proto);
        ChainMap ->
            maps:is_key(PropKey, ChainMap)
    end;
has_prop_on_proto(PropKey, Proto) ->
    has_prop_chain(PropKey, Proto).

has_own_prop({ts_arr, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> -> true;
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} ->
                    case arr_elems_member(Ref, Idx) of
                        true -> true;
                        false ->
                            #{props := Props} = get_heap_internal(Ref),
                            maps:is_key(PropKey, Props)
                    end;
                false ->
                    #{props := Props} = get_heap_internal(Ref),
                    maps:is_key(PropKey, Props)
            end
    end;
has_own_prop({ts_typed_arr, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    #{length := Len, props := Props} = get_heap_internal(Ref),
    case is_array_index(PropKey) of
        {ok, Idx} when Idx < Len -> true;
        _ -> maps:is_key(PropKey, Props)
    end;
has_own_prop({ts_buf, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    #{byte_length := BLen, props := Props} = get_heap_internal(Ref),
    case is_array_index(PropKey) of
        {ok, Idx} when Idx < BLen -> true;
        _ -> maps:is_key(PropKey, Props)
    end;
has_own_prop({ts_fast_fn, _, _, _, _} = Fn, Key) ->
    PropKey = to_prop_key(Key),
    PropKey =:= <<"length">> orelse PropKey =:= <<"name">> orelse fast_fn_has_prop(Fn, PropKey);
has_own_prop({ts_fn, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    #{kind := Kind, props := Props} = get_heap_internal(Ref),
    case PropKey of
        <<"prototype">> when Kind =:= regular; Kind =:= class -> true;
        _ -> maps:is_key(PropKey, Props)
    end;
has_own_prop({ts_regexp, Ref}, Key) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"lastIndex">> -> true;
        _ ->
            case get_heap_internal(Ref) of
                #{props := Props} -> maps:is_key(PropKey, Props);
                _ -> false
            end
    end;
has_own_prop({Tag, Ref}, Key) when
    Tag =:= ts_obj; Tag =:= ts_promise; Tag =:= ts_map; Tag =:= ts_set;
    Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    PropKey = to_prop_key(Key),
    IsoHit = case Tag =:= ts_obj andalso is_integer(Ref) andalso erlang:get(sunbeam_iso_g) =/= undefined of
        true ->
            IsoG = erlang:get(sunbeam_iso_g),
            Ref =:= persistent_term:get({sunbeam_pt, global_ref}, -1)
                andalso ets:member(sunbeam_state, {iso_g, IsoG, PropKey});
        false ->
            false
    end,
    case IsoHit of
        true -> true;
        false ->
            case get_heap_internal(Ref) of
                #{props := Props} -> maps:is_key(PropKey, Props);
                _ -> false
            end
    end;
has_own_prop(Str, Key) when is_binary(Str) ->
    PropKey = to_prop_key(Key),
    case PropKey of
        <<"length">> -> true;
        _ ->
            case is_array_index(PropKey) of
                {ok, Idx} -> Idx < string_utf16_len(Str);
                false -> false
            end
    end;
has_own_prop(_, _) ->
    false.

%%--------------------------------------------------------------------
%% Prototypes, Keys, Freeze / Seal
%%--------------------------------------------------------------------

get_proto({ts_proxy, PRef}) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Proxy revoked">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"getPrototypeOf">>) of
                undefined -> get_proto(Target);
                null -> get_proto(Target);
                Trap -> sunbeam_rt:call(Trap, Handler, [Target])
            end
    end;
get_proto({ts_arr, Ref}) ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            case default_proto(array) of
                undefined -> null;
                P -> P
            end;
        _ ->
            case get_heap_internal(Ref) of
                #{proto := undefined} -> null;
                #{proto := P} -> P;
                _ -> null
            end
    end;
get_proto({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_proto(Fn) of
        undefined -> null;
        P -> P
    end;
get_proto({Tag, Ref}) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_buf; Tag =:= ts_typed_arr; Tag =:= ts_map; Tag =:= ts_set;
    Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    case get_heap_internal(Ref) of
        #{proto := undefined} -> null;
        #{proto := P} -> P;
        _ -> null
    end;
get_proto(Str) when is_binary(Str) -> default_proto(string);
get_proto(N) when is_integer(N); is_float(N) -> default_proto(number);
get_proto({ts_num, _}) -> default_proto(number);
get_proto(B) when is_boolean(B) -> default_proto(boolean);
get_proto({ts_sym, _, _}) -> default_proto(symbol);
get_proto({ts_bigint, _}) -> default_proto(bigint);
get_proto(_) -> null.

set_proto({ts_proxy, PRef}, Proto) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Proxy revoked">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"setPrototypeOf">>) of
                undefined -> set_proto(Target, Proto);
                null -> set_proto(Target, Proto);
                Trap ->
                    _ = sunbeam_rt:call(Trap, Handler, [Target, Proto]),
                    {ts_proxy, PRef}
            end
    end;
set_proto({Tag, Ref} = Obj, Proto) when
    Tag =:= ts_obj; Tag =:= ts_arr; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_buf; Tag =:= ts_typed_arr; Tag =:= ts_map; Tag =:= ts_set;
    Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    if Tag =:= ts_arr -> mark_arr_slow(Ref); true -> ok end,
    Entry = get_heap_for_write(Ref),
    sunbeam_rt:maybe_escape_for_target(Ref, Proto),
    case Entry of
        #{split_props := true} when is_integer(Ref) ->
            case ets:member(sunbeam_props, {Ref, '$proto'}) of
                true ->
                    sunbeam_gc:barrier_ets_old(sunbeam_props, {Ref, '$proto'}),
                    ets:insert(sunbeam_props, {{Ref, '$proto'}, Proto}),
                    sunbeam_gc:barrier_write(Ref, Proto);
                false -> ok
            end;
        _ -> ok
    end,
    put_heap_noscan(Ref, Entry#{proto => Proto}),
    case is_integer(Ref) andalso ets:member(sunbeam_cached_protos, Ref) of
        true -> invalidate_proto_cache(Ref);
        false -> ok
    end,
    Obj;
set_proto({ts_fast_fn, _, _, _, _} = Fn, Proto) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => Proto};
        E -> E#{proto => Proto}
    end,
    fast_fn_put_entry(Fn, Entry),
    Fn;
set_proto(Other, _Proto) ->
    Other.

own_keys({ts_proxy, PRef}) ->
    case get_heap_internal(PRef) of
        #{revoked := true} ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Proxy revoked">>));
        #{target := Target, handler := Handler} ->
            case get_prop(Handler, <<"ownKeys">>) of
                undefined -> own_keys(Target);
                null -> own_keys(Target);
                Trap ->
                    Arr = sunbeam_rt:call(Trap, Handler, [Target]),
                    [to_prop_key(K) || K <- array_to_list(Arr)]
            end
    end;
own_keys({ts_arr, Ref}) ->
    IdxKeys = arr_present_idx_keys(Ref, arr_get_len(Ref)),
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            IdxKeys ++ [<<"length">>];
        _ ->
            Order = entry_order(get_heap_internal(Ref)),
            {StrKeys, SymKeys} = split_str_sym_keys(Order),
            IdxKeys ++ [<<"length">>] ++ StrKeys ++ SymKeys
    end;
own_keys({ts_typed_arr, Ref}) ->
    #{length := Len} = Entry = get_heap_internal(Ref),
    Order = entry_order(Entry),
    IdxKeys = [integer_to_binary(I) || I <- lists:seq(0, Len - 1)],
    {StrKeys, SymKeys} = split_str_sym_keys(Order),
    IdxKeys ++ StrKeys ++ SymKeys;
own_keys({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} ->
            Extra = [K || K <- maps:keys(Props), K =/= <<"length">>, K =/= <<"name">>],
            sort_js_own_keys([<<"length">>, <<"name">> | Extra]);
        _ ->
            [<<"length">>, <<"name">>]
    end;
own_keys({Tag, Ref}) when Tag =:= ts_map; Tag =:= ts_set ->
    #{props := Props} = get_heap_internal(Ref),
    sort_js_own_keys(maps:keys(Props));
own_keys({Tag, Ref}) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise; Tag =:= ts_buf;
    Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    Order = entry_order(get_heap_internal(Ref)),
    sort_js_own_keys(Order);
own_keys(Str) when is_binary(Str) ->
    Len = string_utf16_len(Str),
    [integer_to_binary(I) || I <- lists:seq(0, Len - 1)] ++ [<<"length">>];
own_keys(_) ->
    [].

own_string_keys(Obj) ->
    [K || K <- own_keys(Obj), is_binary(K)].

own_symbol_keys({ts_arr, Ref}) ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] -> [];
        _ ->
            filter_sym_keys(entry_order(get_heap_internal(Ref)))
    end;
own_symbol_keys({Tag, Ref}) when Tag =:= ts_map; Tag =:= ts_set ->
    #{props := Props} = get_heap_internal(Ref),
    filter_sym_keys(maps:keys(Props));
own_symbol_keys({Tag, Ref}) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise; Tag =:= ts_buf;
    Tag =:= ts_typed_arr; Tag =:= ts_regexp; Tag =:= ts_date; Tag =:= ts_gen; Tag =:= ts_err ->
    filter_sym_keys(entry_order(get_heap_internal(Ref)));
own_symbol_keys({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} -> filter_sym_keys(maps:keys(Props));
        _ -> []
    end;
own_symbol_keys({ts_proxy, _} = Proxy) ->
    filter_sym_keys(own_keys(Proxy));
own_symbol_keys(_) ->
    [].

filter_sym_keys([]) -> [];
filter_sym_keys([{ts_sym, _, _} = S | T]) -> [S | filter_sym_keys(T)];
filter_sym_keys([_ | T]) -> filter_sym_keys(T).

arr_present_idx_keys(_Ref, 0) ->
    [];
arr_present_idx_keys(Ref, Len) when Len =< 512 ->
    arr_present_idx_loop(Ref, Len - 1, []);
arr_present_idx_keys({lref, Tab, Id}, _Len) ->
    Idxs = case erlang:get(sunbeam_arena_pdict) of
        Tab ->
            case erlang:get(-Id) of
                {arr, _, _, M} -> lists:sort(maps:keys(M));
                {arr_slow, _, _, M, _} -> lists:sort(maps:keys(M));
                _ -> []
            end;
        _ ->
            lists:sort(ets:select(sunbeam_rt:real_arena_tab(Tab), [{{{ae, Id, '$1'}, '_'}, [], ['$1']}]))
    end,
    [integer_to_binary(I) || I <- Idxs];
arr_present_idx_keys(Ref, _Len) ->
    Idxs = lists:sort(ets:select(sunbeam_arr_elems, [{{{Ref, '$1'}, '_'}, [], ['$1']}])),
    [integer_to_binary(I) || I <- Idxs].

arr_present_idx_loop(_Ref, I, Acc) when I < 0 ->
    Acc;
arr_present_idx_loop(Ref, I, Acc) ->
    case arr_elems_member(Ref, I) of
        true -> arr_present_idx_loop(Ref, I - 1, [integer_to_binary(I) | Acc]);
        false -> arr_present_idx_loop(Ref, I - 1, Acc)
    end.

own_enumerable_keys({ts_arr, Ref}) ->
    IdxKeys = arr_present_idx_keys(Ref, arr_get_len(Ref)),
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] ->
            IdxKeys;
        _ ->
            #{props := Props} = Entry = get_heap_internal(Ref),
            Order = entry_order(Entry),
            Extra = [K || K <- Order, is_binary(K), is_desc_enumerable(maps:get(K, Props))],
            IdxKeys ++ Extra
    end;
own_enumerable_keys({ts_typed_arr, Ref}) ->
    #{length := Len, props := Props} = Entry = get_heap_internal(Ref),
    Order = entry_order(Entry),
    IdxKeys = [integer_to_binary(I) || I <- lists:seq(0, Len - 1)],
    Extra = [K || K <- Order, is_binary(K), is_desc_enumerable(maps:get(K, Props))],
    IdxKeys ++ Extra;
own_enumerable_keys({ts_buf, Ref}) ->
    #{byte_length := BLen, props := Props} = Entry = get_heap_internal(Ref),
    Order = entry_order(Entry),
    IdxKeys = [integer_to_binary(I) || I <- lists:seq(0, BLen - 1)],
    Extra = [K || K <- Order, is_binary(K), is_desc_enumerable(maps:get(K, Props))],
    IdxKeys ++ Extra;
own_enumerable_keys({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} ->
            Keys = [K || {K, D} <- maps:to_list(Props), is_binary(K), is_desc_enumerable(D)],
            sort_js_own_keys(Keys);
        _ ->
            []
    end;
own_enumerable_keys({ts_proxy, PRef}) ->
    case get_heap_internal(PRef) of
        #{target := Target} -> own_enumerable_keys(Target);
        _ -> []
    end;
own_enumerable_keys({Tag, Ref}) when Tag =:= ts_map; Tag =:= ts_set ->
    #{props := Props} = get_heap_internal(Ref),
    Keys = [K || {K, D} <- maps:to_list(Props), is_binary(K), is_desc_enumerable(D)],
    sort_js_own_keys(Keys);
own_enumerable_keys({Tag, Ref}) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_regexp; Tag =:= ts_date;
    Tag =:= ts_gen; Tag =:= ts_err ->
    Entry = get_heap_keys_entry(Ref),
    #{props := Props} = Entry,
    case Entry of
        #{rorder := RevOrder} ->
            {Keys, HasIdx} = scan_rorder_enum_str(RevOrder, Props, [], false),
            case HasIdx of
                true -> sort_js_own_keys(Keys);
                false -> Keys
            end;
        _ ->
            Order = entry_order(Entry),
            Keys = [K || K <- Order, is_binary(K), is_desc_enumerable(maps:get(K, Props))],
            sort_js_own_keys(Keys)
    end;
own_enumerable_keys(Str) when is_binary(Str) ->
    Len = string_utf16_len(Str),
    [integer_to_binary(I) || I <- lists:seq(0, Len - 1)];
own_enumerable_keys(_) ->
    [].

scan_rorder_enum_str([], _Props, Acc, HasIdx) ->
    {Acc, HasIdx};
scan_rorder_enum_str([K | Rest], Props, Acc, HasIdx) when is_binary(K) ->
    case maps:find(K, Props) of
        {ok, {v, _}} ->
            HasIdx1 = HasIdx orelse is_possible_array_index(K),
            scan_rorder_enum_str(Rest, Props, [K | Acc], HasIdx1);
        {ok, {desc, #{enumerable := true}}} ->
            HasIdx1 = HasIdx orelse is_possible_array_index(K),
            scan_rorder_enum_str(Rest, Props, [K | Acc], HasIdx1);
        _ ->
            scan_rorder_enum_str(Rest, Props, Acc, HasIdx)
    end;
scan_rorder_enum_str([_ | Rest], Props, Acc, HasIdx) ->
    scan_rorder_enum_str(Rest, Props, Acc, HasIdx).

get_heap_keys_entry(Ref) when is_integer(Ref), Ref < ?POST_INIT_REF_BASE ->
    case const_or_pt_ro(Ref) of
        {ro, Entry} -> Entry;
        {static, _Flat, Entry} -> Entry;
        {fn_lite, Kind, CallSpec, Name, Arity} -> materialize_fn_entry(Kind, CallSpec, Name, Arity);
        undefined ->
            case ets:lookup(sunbeam_heap, Ref) of
                [{Ref, Entry}] -> Entry;
                [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] -> materialize_fn_entry(Kind, CallSpec, Name, Arity);
                _ -> #{props => #{}, rorder => []}
            end
    end;
get_heap_keys_entry(Ref) when is_integer(Ref) ->
    case ets:lookup(sunbeam_heap, Ref) of
        [{Ref, Entry}] -> Entry;
        [{Ref, fn_lite, Kind, CallSpec, Name, Arity}] -> materialize_fn_entry(Kind, CallSpec, Name, Arity);
        _ -> #{props => #{}, rorder => []}
    end;
get_heap_keys_entry(Ref) ->
    get_heap_internal(Ref).

own_enumerable_symbols({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} ->
            [K || {K, D} <- maps:to_list(Props), is_tuple(K), element(1, K) =:= ts_sym, is_desc_enumerable(D)];
        _ ->
            []
    end;
own_enumerable_symbols({ts_proxy, PRef}) ->
    case get_heap_internal(PRef) of
        #{target := Target} -> own_enumerable_symbols(Target);
        _ -> []
    end;
own_enumerable_symbols({Tag, Ref}) when Tag =:= ts_map; Tag =:= ts_set ->
    #{props := Props} = get_heap_internal(Ref),
    [K || {K, D} <- maps:to_list(Props), is_tuple(K), element(1, K) =:= ts_sym, is_desc_enumerable(D)];
own_enumerable_symbols({ts_arr, Ref}) ->
    case arr_len_lookup(Ref) of
        [{_, _Len, 0}] -> [];
        _ ->
            #{props := Props} = Entry = get_heap_internal(Ref),
            Order = entry_order(Entry),
            [K || K <- Order, is_tuple(K), element(1, K) =:= ts_sym, is_desc_enumerable(maps:get(K, Props))]
    end;
own_enumerable_symbols({Tag, Ref}) when
    Tag =:= ts_obj; Tag =:= ts_fn; Tag =:= ts_promise;
    Tag =:= ts_typed_arr; Tag =:= ts_buf; Tag =:= ts_regexp; Tag =:= ts_date;
    Tag =:= ts_gen; Tag =:= ts_err ->
    #{props := Props} = Entry = get_heap_internal(Ref),
    Order = entry_order(Entry),
    [K || K <- Order, is_tuple(K), element(1, K) =:= ts_sym, is_desc_enumerable(maps:get(K, Props))];
own_enumerable_symbols(_) ->
    [].

is_desc_enumerable({v, _}) -> true;
is_desc_enumerable({desc, M}) -> maps:get(enumerable, M, false).

sort_js_own_keys(Keys) ->
    case keys_need_sort(Keys) of
        false ->
            Keys;
        true ->
            {Idxs, Strs, Syms} = lists:foldr(
                fun(K, {IAcc, SAcc, SymAcc}) ->
                    case K of
                        {ts_sym, _, _} -> {IAcc, SAcc, [K | SymAcc]};
                        B when is_binary(B) ->
                            case is_array_index(B) of
                                {ok, I} -> {[{I, B} | IAcc], SAcc, SymAcc};
                                false -> {IAcc, [B | SAcc], SymAcc}
                            end
                    end
                end,
                {[], [], []},
                Keys
            ),
            SortedIdxs = [B || {_, B} <- lists:keysort(1, Idxs)],
            SortedIdxs ++ Strs ++ Syms
    end.

keys_need_sort([]) -> false;
keys_need_sort([<<C, _/binary>> | _]) when C >= $0, C =< $9 -> true;
keys_need_sort([{ts_sym, _, _} | T]) -> keys_has_bin(T);
keys_need_sort([_ | T]) -> keys_need_sort(T).

keys_has_bin([]) -> false;
keys_has_bin([B | _]) when is_binary(B) -> true;
keys_has_bin([_ | T]) -> keys_has_bin(T).

split_str_sym_keys(Order) ->
    lists:partition(fun(K) -> is_binary(K) end, Order).

prevent_extensions({ts_fast_fn, _, _, _, _} = Fn) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => default_proto(function)};
        E -> E
    end,
    fast_fn_put_entry(Fn, Entry#{extensible => false}),
    Fn;
prevent_extensions(Obj) ->
    case is_object_like(Obj) of
        false -> Obj;
        true ->
            Ref = heap_ref(Obj),
            if is_integer(Ref) -> sunbeam_rt:overlay_flush_if_obj(Ref); true -> ok end,
            if element(1, Obj) =:= ts_arr -> mark_arr_slow(Ref); true -> ok end,
            Entry = get_heap_for_write(Ref),
            put_heap_noscan(Ref, Entry#{extensible => false}),
            Obj
    end.

seal({ts_fast_fn, _, _, _, _} = Fn) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => default_proto(function)};
        E -> E
    end,
    Props = maps:get(props, Entry, #{}),
    NewProps = maps:map(
        fun(_K, Desc) ->
            M = normalize_desc(Desc),
            {desc, M#{configurable => false}}
        end,
        Props
    ),
    fast_fn_put_entry(Fn, Entry#{props => NewProps, extensible => false, sealed => true}),
    Fn;
seal(Obj) ->
    case is_object_like(Obj) of
        false -> Obj;
        true ->
            Ref = heap_ref(Obj),
            if is_integer(Ref) -> sunbeam_rt:overlay_flush_if_obj(Ref); true -> ok end,
            if element(1, Obj) =:= ts_arr -> mark_arr_slow(Ref); true -> ok end,
            Entry = #{props := Props} = get_heap_for_write(Ref),
            case Entry of
                #{split_props := true} -> evict_split_props(Ref, Props);
                _ -> ok
            end,
            NewProps = maps:map(
                fun(_K, Desc) ->
                    M = normalize_desc(Desc),
                    {desc, M#{configurable => false}}
                end,
                Props
            ),
            Cleaned = maps:remove(split_props, Entry),
            put_heap_noscan(Ref, Cleaned#{props => NewProps, extensible => false, sealed => true}),
            Obj
    end.

freeze({ts_fast_fn, _, _, _, _} = Fn) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => default_proto(function)};
        E -> E
    end,
    Props = maps:get(props, Entry, #{}),
    NewProps = maps:map(
        fun(_K, Desc) ->
            M = normalize_desc(Desc),
            M1 = M#{configurable => false},
            M2 = case maps:is_key(get, M1) orelse maps:is_key(set, M1) of
                true -> M1;
                false -> M1#{writable => false}
            end,
            {desc, M2}
        end,
        Props
    ),
    fast_fn_put_entry(Fn, Entry#{props => NewProps, extensible => false, frozen => true}),
    Fn;
freeze(Obj) ->
    case is_object_like(Obj) of
        false -> Obj;
        true ->
            Ref = heap_ref(Obj),
            if is_integer(Ref) -> sunbeam_rt:overlay_flush_if_obj(Ref); true -> ok end,
            if element(1, Obj) =:= ts_arr -> mark_arr_slow(Ref); true -> ok end,
            Entry = #{props := Props} = get_heap_for_write(Ref),
            case Entry of
                #{split_props := true} -> evict_split_props(Ref, Props);
                _ -> ok
            end,
            NewProps = maps:map(
                fun(_K, Desc) ->
                    M = normalize_desc(Desc),
                    M1 = M#{configurable => false},
                    M2 = case maps:is_key(get, M1) orelse maps:is_key(set, M1) of
                        true -> M1;
                        false -> M1#{writable => false}
                    end,
                    {desc, M2}
                end,
                Props
            ),
            Cleaned = maps:remove(split_props, Entry),
            put_heap_noscan(Ref, Cleaned#{props => NewProps, extensible => false, frozen => true}),
            Obj
    end.

is_extensible({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{extensible := Ext} -> Ext;
        _ -> true
    end;
is_extensible(Obj) ->
    case is_object_like(Obj) of
        false -> false;
        true ->
            #{extensible := Ext} = get_heap_internal(heap_ref(Obj)),
            Ext
    end.

is_sealed({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{extensible := false, props := Props} ->
            lists:all(
                fun(D) -> not maps:get(configurable, normalize_desc(D), true) end,
                maps:values(Props)
            );
        _ -> false
    end;
is_sealed(Obj) ->
    case is_object_like(Obj) of
        false -> true;
        true ->
            #{extensible := Ext, props := Props} = get_heap_internal(heap_ref(Obj)),
            (not Ext) andalso lists:all(
                fun(D) -> not maps:get(configurable, normalize_desc(D), true) end,
                maps:values(Props)
            )
    end.

is_frozen({ts_fast_fn, _, _, _, _} = Fn) ->
    case fast_fn_get_entry(Fn) of
        #{extensible := false, props := Props} ->
            lists:all(
                fun(D) ->
                    M = normalize_desc(D),
                    (not maps:get(configurable, M, true)) andalso
                    (maps:is_key(get, M) orelse maps:is_key(set, M) orelse not maps:get(writable, M, true))
                end,
                maps:values(Props)
            );
        _ -> false
    end;
is_frozen(Obj) ->
    case is_object_like(Obj) of
        false -> true;
        true ->
            #{extensible := Ext, props := Props} = get_heap_internal(heap_ref(Obj)),
            (not Ext) andalso lists:all(
                fun(D) ->
                    M = normalize_desc(D),
                    (not maps:get(configurable, M, true)) andalso
                    (maps:is_key(get, M) orelse maps:is_key(set, M) orelse (not maps:get(writable, M, true)))
                end,
                maps:values(Props)
            )
    end.

%%--------------------------------------------------------------------
%% Private Fields
%%--------------------------------------------------------------------

init_private(Obj, BrandBin, FieldBin, Val) ->
    Ref = heap_ref(Obj),
    Entry = get_heap_internal(Ref),
    Priv = maps:get(private, Entry, #{}),
    sunbeam_rt:maybe_escape_for_target(Ref, Val),
    put_heap_noscan(Ref, Entry#{private => Priv#{{BrandBin, FieldBin} => Val}}),
    Val.

get_private(Obj, BrandBin, FieldBin) ->
    case is_object_like(Obj) of
        false ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot read private member from non-object">>));
        true ->
            Entry = get_heap_internal(heap_ref(Obj)),
            Priv = maps:get(private, Entry, #{}),
            case maps:find({BrandBin, FieldBin}, Priv) of
                {ok, Val} -> Val;
                error ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot read private member #", FieldBin/binary, " from an object whose class did not declare it">>))
            end
    end.

set_private(Obj, BrandBin, FieldBin, Val) ->
    case is_object_like(Obj) of
        false ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot write private member to non-object">>));
        true ->
            Ref = heap_ref(Obj),
            Entry = get_heap_internal(Ref),
            Priv = maps:get(private, Entry, #{}),
            case maps:is_key({BrandBin, FieldBin}, Priv) of
                true ->
                    sunbeam_rt:maybe_escape_for_target(Ref, Val),
                    put_heap_noscan(Ref, Entry#{private => Priv#{{BrandBin, FieldBin} => Val}}),
                    Val;
                false ->
                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot write private member #", FieldBin/binary, " to an object whose class did not declare it">>))
            end
    end.

%%====================================================================
%% Classes
%%====================================================================

create_class(NameBin, CtorFn, SuperClass) ->
    create_class_internal(NameBin, CtorFn, SuperClass, class).

%% ES5-style constructor function with prototype/static inheritance (callable with or without `new`,
%% e.g. Node.js EventEmitter, Stream, Readable, Writable, Transform via `Stream.call(this)`).
create_ctor(NameBin, CtorFn, SuperClass) ->
    create_class_internal(NameBin, CtorFn, SuperClass, regular).

create_class_internal(NameBin, CtorFn, SuperClass, Kind) ->
    SuperProto = case SuperClass of
        null -> null;
        undefined -> default_proto(object);
        _ -> get_prop(SuperClass, <<"prototype">>)
    end,
    ClassProto = new_object_with_proto(SuperProto),
    Ref = alloc_ref(),
    FnProto = case SuperClass of
        null -> default_proto(function);
        undefined -> default_proto(function);
        _ -> SuperClass
    end,
    Arity = case CtorFn of
        {ts_fn, CRef} ->
            case get_heap_internal(CRef) of
                #{arity := A} -> A;
                _ -> 0
            end;
        _ -> 0
    end,
    ClassObj = {ts_fn, Ref},
    define_property(ClassProto, <<"constructor">>, #{
        value => ClassObj, writable => true, enumerable => false, configurable => true
    }),
    Props = #{
        <<"name">> => {desc, #{value => NameBin, writable => false, enumerable => false, configurable => true}},
        <<"length">> => {desc, #{value => Arity, writable => false, enumerable => false, configurable => true}},
        <<"prototype">> => {desc, #{value => ClassProto, writable => false, enumerable => false, configurable => false}}
    },
    Entry = #{
        type => fn,
        call => {class, CtorFn, SuperClass},
        name => NameBin,
        arity => Arity,
        kind => Kind,
        props => Props,
        rorder => [<<"prototype">>, <<"name">>, <<"length">>],
        proto => FnProto,
        extensible => true
    },
    put_heap_new(Ref, Entry),
    sunbeam_rt:register_fn_call(Ref, Kind, {class, CtorFn, SuperClass}),
    ClassObj.

define_method(ClassFn, Key, MethodFn, IsStatic) ->
    Target = case IsStatic of
        true -> ClassFn;
        false -> get_prop(ClassFn, <<"prototype">>)
    end,
    define_property(Target, Key, #{
        value => MethodFn, writable => true, enumerable => false, configurable => true
    }),
    ok.

define_accessor(ClassFn, Key, Kind, Fn, IsStatic) ->
    Target = case IsStatic of
        true -> ClassFn;
        false -> get_prop(ClassFn, <<"prototype">>)
    end,
    case Kind of
        get -> define_getter(Target, Key, Fn);
        set -> define_setter(Target, Key, Fn)
    end,
    ok.

%%====================================================================
%% Operators & Coercions
%%====================================================================

add(A, B) when is_integer(A), is_integer(B), A >= -4503599627370495, A =< 4503599627370495, B >= -4503599627370495, B =< 4503599627370495 -> A + B;
add(A, B) when is_binary(A), is_binary(B) -> concat_wtf8(A, B);
add(A, B) when is_number(A), is_number(B) -> safe_num(A + B);
add(A, B) ->
    PA = to_primitive(A, default),
    PB = to_primitive(B, default),
    case is_binary(PA) orelse is_binary(PB) orelse is_otp_atom(PA) orelse is_otp_atom(PB) of
        true ->
            concat_wtf8(to_string(PA), to_string(PB));
        false ->
            case {PA, PB} of
                {{ts_bigint, X}, {ts_bigint, Y}} -> {ts_bigint, X + Y};
                {{ts_bigint, _}, _} -> bigint_mix_error();
                {_, {ts_bigint, _}} -> bigint_mix_error();
                _ -> num_add(to_number(PA), to_number(PB))
            end
    end.

sub(A, B) when is_integer(A), is_integer(B), A >= -4503599627370495, A =< 4503599627370495, B >= -4503599627370495, B =< 4503599627370495 -> A - B;
sub(A, B) when is_number(A), is_number(B) -> safe_num(A - B);
sub({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X - Y};
sub({ts_bigint, _}, _) -> bigint_mix_error();
sub(_, {ts_bigint, _}) -> bigint_mix_error();
sub(A, B) -> num_sub(to_number(A), to_number(B)).

mul(A, B) when is_integer(A), is_integer(B), A >= -67108864, A =< 67108864, B >= -67108864, B =< 67108864 -> A * B;
mul({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X * Y};
mul({ts_bigint, _}, _) -> bigint_mix_error();
mul(_, {ts_bigint, _}) -> bigint_mix_error();
mul(A, B) -> num_mul(to_number(A), to_number(B)).

div_op(A, B) when is_integer(A), is_integer(B), B =/= 0 ->
    case A rem B of
        0 -> A div B;
        _ -> A / B
    end;
div_op({ts_bigint, _}, {ts_bigint, 0}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Division by zero">>));
div_op({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X div Y};
div_op({ts_bigint, _}, _) -> bigint_mix_error();
div_op(_, {ts_bigint, _}) -> bigint_mix_error();
div_op(A, B) -> num_div(to_number(A), to_number(B)).

rem_op(A, B) when is_integer(A), is_integer(B), B =/= 0 -> A rem B;
rem_op({ts_bigint, _}, {ts_bigint, 0}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Division by zero">>));
rem_op({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X rem Y};
rem_op({ts_bigint, _}, _) -> bigint_mix_error();
rem_op(_, {ts_bigint, _}) -> bigint_mix_error();
rem_op(A, B) -> num_rem(to_number(A), to_number(B)).

pow({ts_bigint, _}, {ts_bigint, Y}) when Y < 0 ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"RangeError">>, <<"Exponent must be positive">>));
pow({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, int_pow(X, Y)};
pow({ts_bigint, _}, _) -> bigint_mix_error();
pow(_, {ts_bigint, _}) -> bigint_mix_error();
pow(A, B) -> num_pow(to_number(A), to_number(B)).

int_pow(_Base, 0) -> 1;
int_pow(Base, Exp) when Exp > 0 ->
    Half = int_pow(Base, Exp div 2),
    case Exp rem 2 of
        0 -> Half * Half;
        1 -> Half * Half * Base
    end.

num_add({ts_num, nan}, _) -> {ts_num, nan};
num_add(_, {ts_num, nan}) -> {ts_num, nan};
num_add({ts_num, inf}, {ts_num, neg_inf}) -> {ts_num, nan};
num_add({ts_num, neg_inf}, {ts_num, inf}) -> {ts_num, nan};
num_add({ts_num, inf}, _) -> {ts_num, inf};
num_add(_, {ts_num, inf}) -> {ts_num, inf};
num_add({ts_num, neg_inf}, _) -> {ts_num, neg_inf};
num_add(_, {ts_num, neg_inf}) -> {ts_num, neg_inf};
num_add(X, Y) -> safe_num(X + Y).

num_sub({ts_num, nan}, _) -> {ts_num, nan};
num_sub(_, {ts_num, nan}) -> {ts_num, nan};
num_sub({ts_num, inf}, {ts_num, inf}) -> {ts_num, nan};
num_sub({ts_num, neg_inf}, {ts_num, neg_inf}) -> {ts_num, nan};
num_sub({ts_num, inf}, _) -> {ts_num, inf};
num_sub({ts_num, neg_inf}, _) -> {ts_num, neg_inf};
num_sub(_, {ts_num, inf}) -> {ts_num, neg_inf};
num_sub(_, {ts_num, neg_inf}) -> {ts_num, inf};
num_sub(X, Y) -> safe_num(X - Y).

num_mul({ts_num, nan}, _) -> {ts_num, nan};
num_mul(_, {ts_num, nan}) -> {ts_num, nan};
num_mul({ts_num, inf}, X) when X == 0 -> {ts_num, nan};
num_mul(X, {ts_num, inf}) when X == 0 -> {ts_num, nan};
num_mul({ts_num, neg_inf}, X) when X == 0 -> {ts_num, nan};
num_mul(X, {ts_num, neg_inf}) when X == 0 -> {ts_num, nan};
num_mul({ts_num, inf}, {ts_num, inf}) -> {ts_num, inf};
num_mul({ts_num, neg_inf}, {ts_num, neg_inf}) -> {ts_num, inf};
num_mul({ts_num, inf}, {ts_num, neg_inf}) -> {ts_num, neg_inf};
num_mul({ts_num, neg_inf}, {ts_num, inf}) -> {ts_num, neg_inf};
num_mul({ts_num, inf}, X) -> if X > 0 -> {ts_num, inf}; true -> {ts_num, neg_inf} end;
num_mul(X, {ts_num, inf}) -> if X > 0 -> {ts_num, inf}; true -> {ts_num, neg_inf} end;
num_mul({ts_num, neg_inf}, X) -> if X > 0 -> {ts_num, neg_inf}; true -> {ts_num, inf} end;
num_mul(X, {ts_num, neg_inf}) -> if X > 0 -> {ts_num, neg_inf}; true -> {ts_num, inf} end;
num_mul(X, Y) ->
    try safe_num(X * Y)
    catch error:badarith ->
        if (X > 0 andalso Y > 0) orelse (X < 0 andalso Y < 0) -> {ts_num, inf}; true -> {ts_num, neg_inf} end
    end.

num_div({ts_num, nan}, _) -> {ts_num, nan};
num_div(_, {ts_num, nan}) -> {ts_num, nan};
num_div({ts_num, S1}, {ts_num, S2}) when (S1 =:= inf orelse S1 =:= neg_inf), (S2 =:= inf orelse S2 =:= neg_inf) -> {ts_num, nan};
num_div({ts_num, inf}, Y) -> if Y >= 0 -> {ts_num, inf}; true -> {ts_num, neg_inf} end;
num_div({ts_num, neg_inf}, Y) -> if Y >= 0 -> {ts_num, neg_inf}; true -> {ts_num, inf} end;
num_div(_, {ts_num, inf}) -> 0;
num_div(_, {ts_num, neg_inf}) -> 0;
num_div(X, Y) when Y == 0 ->
    if
        X == 0 -> {ts_num, nan};
        X > 0 -> {ts_num, inf};
        true -> {ts_num, neg_inf}
    end;
num_div(X, Y) when is_integer(X), is_integer(Y), (X rem Y) =:= 0 ->
    X div Y;
num_div(X, Y) ->
    try safe_num(X / Y)
    catch error:badarith ->
        if (X > 0 andalso Y > 0) orelse (X < 0 andalso Y < 0) -> {ts_num, inf}; true -> {ts_num, neg_inf} end
    end.

num_rem({ts_num, nan}, _) -> {ts_num, nan};
num_rem(_, {ts_num, nan}) -> {ts_num, nan};
num_rem({ts_num, inf}, _) -> {ts_num, nan};
num_rem({ts_num, neg_inf}, _) -> {ts_num, nan};
num_rem(_, Y) when Y == 0 -> {ts_num, nan};
num_rem(X, {ts_num, inf}) -> X;
num_rem(X, {ts_num, neg_inf}) -> X;
num_rem(X, Y) when is_integer(X), is_integer(Y) -> X rem Y;
num_rem(X, Y) ->
    math:fmod(float(X), float(Y)).

num_pow(_, Y) when Y == 0 -> 1;
num_pow(_, {ts_num, nan}) -> {ts_num, nan};
num_pow({ts_num, nan}, _) -> {ts_num, nan};
num_pow(X, Y) when is_integer(X), is_integer(Y), Y >= 0, Y =< 50 ->
    Res = int_pow(X, Y),
    if abs(Res) =< 9007199254740991 -> Res; true -> float_pow(float(X), float(Y)) end;
num_pow({ts_num, inf}, Y) ->
    case num_gt(Y, 0) of true -> {ts_num, inf}; false -> 0 end;
num_pow({ts_num, neg_inf}, Y) ->
    IsOddInt = is_integer(Y) andalso (abs(Y) rem 2 =:= 1),
    case num_gt(Y, 0) of
        true -> if IsOddInt -> {ts_num, neg_inf}; true -> {ts_num, inf} end;
        false -> 0
    end;
num_pow(X, {ts_num, inf}) ->
    AbsX = abs(X),
    if AbsX > 1 -> {ts_num, inf}; AbsX == 1 -> {ts_num, nan}; true -> 0 end;
num_pow(X, {ts_num, neg_inf}) ->
    AbsX = abs(X),
    if AbsX > 1 -> 0; AbsX == 1 -> {ts_num, nan}; true -> {ts_num, inf} end;
num_pow(X, Y) ->
    float_pow(float(X), float(Y)).

float_pow(X, Y) ->
    if
        X < 0.0 andalso (trunc(Y) /= Y) -> {ts_num, nan};
        true ->
            try
                Res = math:pow(X, Y),
                safe_num(Res)
            catch
                error:badarith -> {ts_num, inf}
            end
    end.

safe_num(F) when is_float(F) ->
    case trunc(F) of
        I when I == F, abs(I) =< 9007199254740991, F /= 0.0 -> I;
        _ -> F
    end;
safe_num(I) when is_integer(I), I >= -9007199254740991, I =< 9007199254740991 -> I;
safe_num(I) when is_integer(I) ->
    try float(I)
    catch error:badarith ->
        if I > 0 -> {ts_num, inf}; true -> {ts_num, neg_inf} end
    end.

%% Bitwise
bit_and(A, B) when is_integer(A), is_integer(B), A >= -2147483648, A =< 2147483647, B >= -2147483648, B =< 2147483647 -> A band B;
bit_and({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X band Y};
bit_and(A, B) -> to_int32(to_int32(A) band to_int32(B)).

bit_or(A, B) when is_integer(A), is_integer(B), A >= -2147483648, A =< 2147483647, B >= -2147483648, B =< 2147483647 -> A bor B;
bit_or({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X bor Y};
bit_or(A, B) -> to_int32(to_int32(A) bor to_int32(B)).

bit_xor(A, B) when is_integer(A), is_integer(B), A >= -2147483648, A =< 2147483647, B >= -2147483648, B =< 2147483647 -> A bxor B;
bit_xor({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X bxor Y};
bit_xor(A, B) -> to_int32(to_int32(A) bxor to_int32(B)).

bit_not({ts_bigint, X}) -> {ts_bigint, bnot X};
bit_not(A) -> to_int32(bnot to_int32(A)).

shl({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X bsl Y};
shl(A, B) -> to_int32(to_int32(A) bsl (to_uint32(B) band 16#1F)).

shr({ts_bigint, X}, {ts_bigint, Y}) -> {ts_bigint, X bsr Y};
shr(A, B) -> to_int32(to_int32(A) bsr (to_uint32(B) band 16#1F)).

ushr(A, B) -> (to_uint32(A) bsr (to_uint32(B) band 16#1F)) band 16#FFFFFFFF.

neg({ts_bigint, X}) -> {ts_bigint, -X};
neg(A) ->
    case to_number(A) of
        {ts_num, nan} -> {ts_num, nan};
        {ts_num, inf} -> {ts_num, neg_inf};
        {ts_num, neg_inf} -> {ts_num, inf};
        0 -> -0.0;
        N -> -N
    end.

pos({ts_bigint, _}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert a BigInt value to a number">>));
pos(A) ->
    to_number(A).

log_not(A) ->
    not to_bool(A).

bigint_mix_error() ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot mix BigInt and other types, use explicit conversions">>)).

%%--------------------------------------------------------------------
%% Equality & Comparisons
%%--------------------------------------------------------------------

strict_eq(A, B) when is_integer(A), is_integer(B) -> A =:= B;
strict_eq(A, B) when is_binary(A), is_binary(B) -> A =:= B;
strict_eq({ts_num, nan}, _) -> false;
strict_eq(_, {ts_num, nan}) -> false;
strict_eq({ts_otp_atom, A}, {ts_otp_atom, B}) -> A =:= B;
strict_eq({ts_otp_atom, A}, B) when is_binary(B) -> atom_to_binary(A, utf8) =:= B;
strict_eq(A, {ts_otp_atom, B}) when is_binary(A) -> A =:= atom_to_binary(B, utf8);
strict_eq(A, B) when is_number(A), is_number(B) -> A == B;
strict_eq(A, B) -> A =:= B.

strict_neq(A, B) when is_integer(A), is_integer(B) -> A =/= B;
strict_neq(A, B) when is_binary(A), is_binary(B) -> A =/= B;
strict_neq(A, B) -> not strict_eq(A, B).

same_value({ts_num, nan}, {ts_num, nan}) -> true;
same_value(A, B) when is_number(A), is_number(B), A == 0, B == 0 ->
    %% Distinguish +0 and -0
    is_neg_zero(A) =:= is_neg_zero(B);
same_value(A, B) -> strict_eq(A, B).

same_value_zero({ts_num, nan}, {ts_num, nan}) -> true;
same_value_zero(A, B) -> strict_eq(A, B).

is_neg_zero(F) when is_float(F), F == 0.0 ->
    <<Sign:1, _/bits>> = <<F/float>>,
    Sign =:= 1;
is_neg_zero(_) -> false.

eq(A, B) ->
    case {A, B} of
        {null, undefined} -> true;
        {undefined, null} -> true;
        {{ts_num, nan}, _} -> false;
        {_, {ts_num, nan}} -> false;
        {{ts_otp_atom, X}, Y} when is_binary(Y) -> atom_to_binary(X, utf8) =:= Y;
        {X, {ts_otp_atom, Y}} when is_binary(X) -> X =:= atom_to_binary(Y, utf8);
        {{ts_otp_atom, X}, {ts_otp_atom, Y}} -> X =:= Y;
        {X, Y} when is_number(X), is_number(Y) -> X == Y;
        {X, Y} when is_binary(X), is_binary(Y) -> X =:= Y;
        {X, Y} when is_boolean(X), is_boolean(Y) -> X =:= Y;
        {{ts_bigint, X}, {ts_bigint, Y}} -> X =:= Y;
        {{ts_bigint, X}, Y} when is_number(Y) -> X == Y;
        {X, {ts_bigint, Y}} when is_number(X) -> X == Y;
        {{ts_bigint, X}, Y} when is_binary(Y) ->
            try new_bigint(Y) =:= {ts_bigint, X} catch _:_ -> false end;
        {X, {ts_bigint, Y}} when is_binary(X) ->
            try new_bigint(X) =:= {ts_bigint, Y} catch _:_ -> false end;
        {X, Y} when is_number(X), is_binary(Y) -> eq(X, to_number(Y));
        {X, Y} when is_binary(X), is_number(Y) -> eq(to_number(X), Y);
        {X, Y} when is_boolean(X) -> eq(to_number(X), Y);
        {X, Y} when is_boolean(Y) -> eq(X, to_number(Y));
        {X, Y} ->
            case {is_object_like(X), is_object_like(Y)} of
                {true, true} -> X =:= Y;
                {true, false} when Y =/= null, Y =/= undefined -> eq(to_primitive(X, default), Y);
                {false, true} when X =/= null, X =/= undefined -> eq(X, to_primitive(Y, default));
                _ -> X =:= Y
            end
    end.

neq(A, B) -> not eq(A, B).

lt(A, B) when is_integer(A), is_integer(B) -> A < B;
lt(A, B) when is_number(A), is_number(B) -> A < B;
lt(A, B) when is_binary(A), is_binary(B) -> A < B;
lt(A, B) ->
    PA = to_primitive(A, number),
    PB = to_primitive(B, number),
    case {PA, PB} of
        {X, Y} when is_binary(X), is_binary(Y) -> X < Y;
        {{ts_bigint, X}, {ts_bigint, Y}} -> X < Y;
        {{ts_bigint, X}, Y} when is_number(Y) -> X < Y;
        {X, {ts_bigint, Y}} when is_number(X) -> X < Y;
        _ -> num_lt(to_number(PA), to_number(PB))
    end.

lte(A, B) when is_integer(A), is_integer(B) -> A =< B;
lte(A, B) when is_number(A), is_number(B) -> A =< B;
lte(A, B) when is_binary(A), is_binary(B) -> A =< B;
lte(A, B) ->
    PA = to_primitive(A, number),
    PB = to_primitive(B, number),
    case {PA, PB} of
        {X, Y} when is_binary(X), is_binary(Y) -> X =< Y;
        {{ts_bigint, X}, {ts_bigint, Y}} -> X =< Y;
        {{ts_bigint, X}, Y} when is_number(Y) -> X =< Y;
        {X, {ts_bigint, Y}} when is_number(X) -> X =< Y;
        _ ->
            NA = to_number(PA),
            NB = to_number(PB),
            (NA =/= {ts_num, nan}) andalso (NB =/= {ts_num, nan}) andalso (not num_lt(NB, NA))
    end.

gt(A, B) when is_integer(A), is_integer(B) -> A > B;
gt(A, B) when is_number(A), is_number(B) -> A > B;
gt(A, B) when is_binary(A), is_binary(B) -> A > B;
gt(A, B) -> lt(B, A).

gte(A, B) when is_integer(A), is_integer(B) -> A >= B;
gte(A, B) when is_number(A), is_number(B) -> A >= B;
gte(A, B) when is_binary(A), is_binary(B) -> A >= B;
gte(A, B) -> lte(B, A).

num_lt({ts_num, nan}, _) -> false;
num_lt(_, {ts_num, nan}) -> false;
num_lt({ts_num, inf}, _) -> false;
num_lt(_, {ts_num, neg_inf}) -> false;
num_lt({ts_num, neg_inf}, _) -> true;
num_lt(_, {ts_num, inf}) -> true;
num_lt(X, Y) -> X < Y.

num_gt(A, B) -> num_lt(B, A).

typeof(undefined) -> <<"undefined">>;
typeof(null) -> <<"object">>;
typeof(true) -> <<"boolean">>;
typeof(false) -> <<"boolean">>;
typeof(N) when is_integer(N); is_float(N) -> <<"number">>;
typeof({ts_num, _}) -> <<"number">>;
typeof(S) when is_binary(S) -> <<"string">>;
typeof({ts_otp_atom, _}) -> <<"string">>;
typeof({ts_bigint, _}) -> <<"bigint">>;
typeof({ts_sym, _, _}) -> <<"symbol">>;
typeof({ts_fn, _}) -> <<"function">>;
typeof({ts_fast_fn, _, _, _, _}) -> <<"function">>;
typeof({ts_proxy, Ref}) ->
    case get_heap_internal(Ref) of
        #{target := Target} -> typeof(Target);
        _ -> <<"object">>
    end;
typeof(F) when is_function(F) -> <<"function">>;
typeof(_) -> <<"object">>.

instanceof(Obj, Ctor) ->
    case is_object_like(Ctor) of
        false ->
            sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Right-hand side of 'instanceof' is not an object">>));
        true ->
            HasInstSym = sunbeam_builtins:well_known_symbol(has_instance),
            case get_prop(Ctor, HasInstSym) of
                Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
                    to_bool(sunbeam_rt:call(Fn, Ctor, [Obj]));
                _ ->
                    case is_object_like(Obj) of
                        false -> false;
                        true ->
                            TargetProto = get_prop(Ctor, <<"prototype">>),
                            case is_object_like(TargetProto) of
                                false ->
                                    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Function has non-object prototype in instanceof check">>));
                                true ->
                                    proto_chain_contains(get_proto(Obj), TargetProto)
                            end
                    end
            end
    end.

proto_chain_contains(null, _) -> false;
proto_chain_contains(undefined, _) -> false;
proto_chain_contains(P, Target) when P =:= Target -> true;
proto_chain_contains(P, Target) -> proto_chain_contains(get_proto(P), Target).

%%--------------------------------------------------------------------
%% Coercions: to_bool, to_number, to_string, to_primitive
%%--------------------------------------------------------------------

to_bool(false) -> false;
to_bool(undefined) -> false;
to_bool(null) -> false;
to_bool(0) -> false;
to_bool(F) when is_float(F), F == 0.0 -> false;
to_bool({ts_num, nan}) -> false;
to_bool(<<>>) -> false;
to_bool({ts_bigint, 0}) -> false;
to_bool(_) -> true.

is_nullish(undefined) -> true;
is_nullish(null) -> true;
is_nullish(_) -> false.

is_otp_atom({ts_otp_atom, _}) -> true;
is_otp_atom(_) -> false.

to_number(N) when is_integer(N); is_float(N) -> N;
to_number({ts_num, _} = N) -> N;
to_number(undefined) -> {ts_num, nan};
to_number(null) -> 0;
to_number(true) -> 1;
to_number(false) -> 0;
to_number(Bin) when is_binary(Bin) -> parse_number_str(Bin);
to_number({ts_otp_atom, A}) -> parse_number_str(atom_to_binary(A, utf8));
to_number({ts_sym, _, _}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert a Symbol value to a number">>));
to_number({ts_bigint, _}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert a BigInt value to a number">>));
to_number(Obj) ->
    to_number(to_primitive(Obj, number)).

to_number_raw(Val) ->
    case to_number(Val) of
        {ts_num, nan} -> 0;
        {ts_num, inf} -> 16#7FFFFFFF;
        {ts_num, neg_inf} -> -16#7FFFFFFF;
        N -> N
    end.

to_int32(Val) ->
    case to_number(Val) of
        {ts_num, _} -> 0;
        N ->
            Int = trunc(N) band 16#FFFFFFFF,
            if Int >= 16#80000000 -> Int - 16#100000000; true -> Int end
    end.

to_uint32(Val) ->
    case to_number(Val) of
        {ts_num, _} -> 0;
        N -> trunc(N) band 16#FFFFFFFF
    end.

parse_number_str(Bin) ->
    S = string:trim(Bin),
    case S of
        <<>> -> 0;
        <<"Infinity">> -> {ts_num, inf};
        <<"+Infinity">> -> {ts_num, inf};
        <<"-Infinity">> -> {ts_num, neg_inf};
        <<"0x", Hex/binary>> -> parse_radix(Hex, 16);
        <<"0X", Hex/binary>> -> parse_radix(Hex, 16);
        <<"0b", Bits/binary>> -> parse_radix(Bits, 2);
        <<"0B", Bits/binary>> -> parse_radix(Bits, 2);
        <<"0o", Oct/binary>> -> parse_radix(Oct, 8);
        <<"0O", Oct/binary>> -> parse_radix(Oct, 8);
        _ ->
            try binary_to_integer(S)
            catch _:_ ->
                %% Handle forms like ".5", "5.", "1e5", "-.5", "+1.5"
                parse_js_float(S)
            end
    end.

parse_radix(<<>>, _) -> {ts_num, nan};
parse_radix(Bin, Base) ->
    try binary_to_integer(Bin, Base)
    catch _:_ -> {ts_num, nan}
    end.

parse_js_float(S) ->
    S1 = case S of
        <<"+", Rest/binary>> -> Rest;
        _ -> S
    end,
    S2 = normalize_float_bin(S1),
    try
        F = binary_to_float(S2),
        safe_num(F)
    catch _:_ ->
        try binary_to_integer(S1)
        catch _:_ -> {ts_num, nan}
        end
    end.

normalize_float_bin(<<"-.", Rest/binary>>) -> <<"-0.", Rest/binary>>;
normalize_float_bin(<<".", Rest/binary>>) -> <<"0.", Rest/binary>>;
normalize_float_bin(Bin) ->
    %% Handle trailing dot like "5." or exponent without dot like "1e5"
    Size = byte_size(Bin),
    case Size > 0 andalso binary:at(Bin, Size - 1) =:= $. of
        true -> <<Bin/binary, "0">>;
        false ->
            case binary:match(Bin, <<".">>) of
                nomatch ->
                    case binary:match(Bin, [<<"e">>, <<"E">>]) of
                        {Pos, 1} ->
                            <<Pre:Pos/binary, Post/binary>> = Bin,
                            <<Pre/binary, ".0", Post/binary>>;
                        nomatch ->
                            Bin
                    end;
                _ ->
                    %% Check ".e" like "5.e2"
                    binary:replace(
                        binary:replace(Bin, <<".e">>, <<".0e">>),
                        <<".E">>, <<".0E">>
                    )
            end
    end.

to_string(Bin) when is_binary(Bin) -> Bin;
to_string(undefined) -> <<"undefined">>;
to_string(null) -> <<"null">>;
to_string(true) -> <<"true">>;
to_string(false) -> <<"false">>;
to_string(N) when is_integer(N); is_float(N) -> format_number(N);
to_string({ts_num, nan}) -> <<"NaN">>;
to_string({ts_num, inf}) -> <<"Infinity">>;
to_string({ts_num, neg_inf}) -> <<"-Infinity">>;
to_string({ts_bigint, I}) -> integer_to_binary(I);
to_string({ts_sym, _, _}) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert a Symbol value to a string">>));
to_string({ts_otp_atom, A}) -> atom_to_binary(A, utf8);
to_string({ts_otp_tuple, T}) -> iolist_to_binary(io_lib:format("~p", [T]));
to_string({ts_otp_charlist, L}) -> unicode:characters_to_binary(L);
to_string({ts_otp_bin, B}) -> B;
to_string(Obj) when is_tuple(Obj) ->
    case is_object_like(Obj) of
        true -> to_string(to_primitive(Obj, string));
        false -> iolist_to_binary(io_lib:format("~p", [Obj]))
    end;
to_string(Other) ->
    iolist_to_binary(io_lib:format("~p", [Other])).

format_number(I) when is_integer(I) ->
    integer_to_binary(I);
format_number(F) when is_float(F) ->
    if
        F == 0.0 -> <<"0">>;
        true ->
            case trunc(F) of
                I when I == F, abs(I) < 1000000000000000000000 ->
                    integer_to_binary(I);
                _ ->
                    float_to_binary(F, [short])
            end
    end;
format_number({ts_num, nan}) -> <<"NaN">>;
format_number({ts_num, inf}) -> <<"Infinity">>;
format_number({ts_num, neg_inf}) -> <<"-Infinity">>.

to_prop_key({ts_sym, _, _} = Sym) -> Sym;
to_prop_key(B) when is_binary(B) -> B;
to_prop_key(I) when is_integer(I) -> integer_to_binary(I);
to_prop_key({ts_otp_atom, A}) -> atom_to_binary(A, utf8);
to_prop_key(Val) -> to_string(Val).

key_to_err_str({ts_sym, _, undefined}) -> <<"Symbol()">>;
key_to_err_str({ts_sym, _, Desc}) -> <<"Symbol(", Desc/binary, ")">>;
key_to_err_str(K) -> to_string(K).

to_primitive(Obj, Hint) ->
    case is_object_like(Obj) of
        false -> Obj;
        true ->
            %% Check Symbol.toPrimitive
            ToPrimSym = sunbeam_builtins:well_known_symbol(to_primitive),
            case get_prop(Obj, ToPrimSym) of
                Exotic when is_tuple(Exotic), (element(1, Exotic) =:= ts_fn orelse element(1, Exotic) =:= ts_fast_fn) ->
                    HintBin = atom_to_binary(Hint, utf8),
                    Res = sunbeam_rt:call(Exotic, Obj, [HintBin]),
                    case is_object_like(Res) of
                        true -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert object to primitive value">>));
                        false -> Res
                    end;
                _ ->
                    Methods = case Hint of
                        string -> [<<"toString">>, <<"valueOf">>];
                        _ -> [<<"valueOf">>, <<"toString">>]
                    end,
                    ordinary_to_primitive(Obj, Methods)
            end
    end.

ordinary_to_primitive(_Obj, []) ->
    sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Cannot convert object to primitive value">>));
ordinary_to_primitive(Obj, [Method | Rest]) ->
    case get_prop(Obj, Method) of
        Fn when is_tuple(Fn), (element(1, Fn) =:= ts_fn orelse element(1, Fn) =:= ts_fast_fn) ->
            Res = sunbeam_rt:call(Fn, Obj, []),
            case is_object_like(Res) of
                false -> Res;
                true -> ordinary_to_primitive(Obj, Rest)
            end;
        _ ->
            ordinary_to_primitive(Obj, Rest)
    end.

%% Concatenate two WTF-8/UTF-8 JS strings, merging a trailing high surrogate
%% (ED A0..AF 80..BF) + leading low surrogate (ED B0..BF 80..BF) into 4-byte UTF-8.
concat_wtf8(A, <<16#ED, C2, C3, Post/binary>> = B) when
    C2 >= 16#B0, C2 =< 16#BF, C3 >= 16#80, C3 =< 16#BF, byte_size(A) >= 3 ->
    PreLen = byte_size(A) - 3,
    case A of
        <<Pre:PreLen/binary, 16#ED, B2, B3>> when B2 >= 16#A0, B2 =< 16#AF, B3 >= 16#80, B3 =< 16#BF ->
            Hi = 16#D800 + ((B2 - 16#A0) bsl 6) + (B3 - 16#80),
            Lo = 16#DC00 + ((C2 - 16#B0) bsl 6) + (C3 - 16#80),
            CP = 16#10000 + ((Hi - 16#D800) bsl 10) + (Lo - 16#DC00),
            <<Pre/binary, CP/utf8, Post/binary>>;
        _ ->
            <<A/binary, B/binary>>
    end;
concat_wtf8(A, B) ->
    <<A/binary, B/binary>>.

concat_template(Parts) when is_list(Parts) ->
    lists:foldl(fun(P, Acc) -> concat_wtf8(Acc, to_string(P)) end, <<>>, Parts).

tagged_template(TagFn, ThisVal, Cooked, Raw, Exprs) ->
    CookedArr = new_array(Cooked),
    RawArr = new_array(Raw),
    freeze(RawArr),
    define_property(CookedArr, <<"raw">>, #{
        value => RawArr, writable => false, enumerable => false, configurable => false
    }),
    freeze(CookedArr),
    sunbeam_rt:call(TagFn, ThisVal, [CookedArr | Exprs]).

%%====================================================================
%% Iteration (for-in, for-of, for-await-of)
%%====================================================================

for_in_keys(undefined) -> [];
for_in_keys(null) -> [];
for_in_keys(Obj) ->
    for_in_collect(Obj, #{}, []).

for_in_collect(undefined, _Seen, Acc) -> lists:reverse(Acc);
for_in_collect(null, _Seen, Acc) -> lists:reverse(Acc);
for_in_collect(Obj, Seen, Acc) ->
    Keys = own_enumerable_keys(Obj),
    {Seen1, Acc1} = lists:foldl(
        fun(K, {S, A}) ->
            case maps:is_key(K, S) of
                true -> {S, A};
                false -> {S#{K => true}, [K | A]}
            end
        end,
        {Seen, Acc},
        Keys
    ),
    for_in_collect(get_proto(Obj), Seen1, Acc1).

get_iterator({ts_gen, _} = Gen) ->
    {gen_iter, Gen};
get_iterator({ts_otp_tuple, Tuple}) ->
    {ts_cell, Ref} = sunbeam_rt:cell_new([sunbeam_otp:from_erlang(E) || E <- tuple_to_list(Tuple)]),
    {cell_list_iter, Ref};
get_iterator(Str) when is_binary(Str) ->
    Chars = [<<C/utf8>> || <<C/utf8>> <= Str],
    {ts_cell, Ref} = sunbeam_rt:cell_new(Chars),
    {cell_list_iter, Ref};
get_iterator(Iterable) ->
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    case get_prop(Iterable, IterSym) of
        IterFn when is_tuple(IterFn), (element(1, IterFn) =:= ts_fn orelse element(1, IterFn) =:= ts_fast_fn) ->
            IterObj = sunbeam_rt:call(IterFn, Iterable, []),
            {js_iter, IterObj};
        _ ->
            case Iterable of
                {ts_arr, _} ->
                    {ts_cell, Ref} = sunbeam_rt:cell_new(array_to_list(Iterable)),
                    {cell_list_iter, Ref};
                _ -> sunbeam_rt:throw_js(sunbeam_rt:make_error(<<"TypeError">>, <<"Value is not iterable">>))
            end
    end.

iter_next(Iter) ->
    case iter_next_with_arg(Iter, undefined) of
        {more, Val} -> {more, Val};
        {done, _} -> done;
        done -> done
    end.

iter_next_with_arg({list_iter, []}, _Arg) ->
    {done, undefined};
iter_next_with_arg({list_iter, _}, _Arg) ->
    %% Note: Erlang terms are immutable, so list_iter must hold a mutable ref!
    %% Should not reach here since we wrap list iterators in a cell below.
    {done, undefined};
iter_next_with_arg({cell_list_iter, CellRef}, _Arg) ->
    case sunbeam_rt:cell_get({ts_cell, CellRef}) of
        [] -> {done, undefined};
        [H | T] ->
            sunbeam_rt:cell_set({ts_cell, CellRef}, T),
            {more, H}
    end;
iter_next_with_arg({gen_iter, Gen}, Arg) ->
    Res = sunbeam_rt:gen_next(Gen, Arg),
    case to_bool(get_prop(Res, <<"done">>)) of
        true -> {done, get_prop(Res, <<"value">>)};
        false -> {more, get_prop(Res, <<"value">>)}
    end;
iter_next_with_arg({js_iter, IterObj}, Arg) ->
    NextFn = get_prop(IterObj, <<"next">>),
    Args = case Arg of
        undefined -> [];
        _ -> [Arg]
    end,
    Res = sunbeam_rt:call(NextFn, IterObj, Args),
    case to_bool(get_prop(Res, <<"done">>)) of
        true -> {done, get_prop(Res, <<"value">>)};
        false -> {more, get_prop(Res, <<"value">>)}
    end.

iter_close({gen_iter, Gen}) ->
    _ = sunbeam_rt:gen_return(Gen, undefined),
    ok;
iter_close({js_iter, IterObj}) ->
    case get_prop(IterObj, <<"return">>) of
        RetFn when is_tuple(RetFn), (element(1, RetFn) =:= ts_fn orelse element(1, RetFn) =:= ts_fast_fn) ->
            _ = sunbeam_rt:call(RetFn, IterObj, []),
            ok;
        _ ->
            ok
    end;
iter_close(_) ->
    ok.

get_async_iterator(Iterable) ->
    AsyncSym = sunbeam_builtins:well_known_symbol(async_iterator),
    case get_prop(Iterable, AsyncSym) of
        AsyncFn when is_tuple(AsyncFn), (element(1, AsyncFn) =:= ts_fn orelse element(1, AsyncFn) =:= ts_fast_fn) ->
            IterObj = sunbeam_rt:call(AsyncFn, Iterable, []),
            {async_js_iter, IterObj};
        _ ->
            {sync_to_async, get_iterator(Iterable)}
    end.

async_iter_next({async_js_iter, IterObj}) ->
    NextFn = get_prop(IterObj, <<"next">>),
    ResPromise = sunbeam_rt:call(NextFn, IterObj, []),
    Res = sunbeam_rt:await(ResPromise),
    case to_bool(get_prop(Res, <<"done">>)) of
        true -> done;
        false -> {more, get_prop(Res, <<"value">>)}
    end;
async_iter_next({sync_to_async, SyncIter}) ->
    case iter_next(SyncIter) of
        {more, Val} -> {more, sunbeam_rt:await(Val)};
        done -> done
    end.

iter_take_rest(Iter) ->
    new_array(collect_iterator(Iter, [])).

make_array_like_iterator(Obj) ->
    IdxCell = sunbeam_rt:cell_new(0),
    IterObj = new_object(),
    NextFn = sunbeam_rt:make_native_fn(fun(_, _) ->
        I = sunbeam_rt:cell_get(IdxCell),
        Len = to_uint32(get_prop(Obj, <<"length">>)),
        case I < Len of
            true ->
                Val = get_prop(Obj, I),
                sunbeam_rt:cell_set(IdxCell, I + 1),
                new_object([{<<"value">>, Val}, {<<"done">>, false}]);
            false ->
                new_object([{<<"value">>, undefined}, {<<"done">>, true}])
        end
    end, <<"next">>, 0),
    set_prop(IterObj, <<"next">>, NextFn),
    IterSym = sunbeam_builtins:well_known_symbol(iterator),
    set_prop(IterObj, IterSym, sunbeam_rt:make_native_fn(fun(This, _) -> This end, <<"[Symbol.iterator]">>, 0)),
    IterObj.

%%====================================================================
%% Internal Helpers
%%====================================================================

heap_ref({_, Ref}) -> Ref.

-define(PT_FAST_FN_SIDE, {sunbeam_pt, has_fast_fn_side}).

fast_fn_has_side() ->
    persistent_term:get(?PT_FAST_FN_SIDE, false).

fast_fn_mark_side() ->
    case fast_fn_has_side() of
        true -> ok;
        false -> persistent_term:put(?PT_FAST_FN_SIDE, true)
    end.

fast_fn_get_entry(Fn) ->
    case fast_fn_has_side() of
        false -> undefined;
        true ->
            case ets:lookup(sunbeam_state, {fast_fn_side, Fn}) of
                [{_, Entry}] -> Entry;
                [] -> undefined
            end
    end.

fast_fn_put_entry(Fn, Entry) ->
    sunbeam_rt:maybe_escape_val(Fn),
    sunbeam_rt:maybe_escape_val(Entry),
    fast_fn_mark_side(),
    sunbeam_gc:barrier_ets_old(sunbeam_state, {fast_fn_side, Fn}),
    ets:insert(sunbeam_state, {{fast_fn_side, Fn}, Entry}),
    sunbeam_gc:barrier({Fn, Entry}),
    ok.

fast_fn_proto(Fn) ->
    case fast_fn_get_entry(Fn) of
        #{proto := P} -> P;
        _ -> default_proto(function)
    end.

fast_fn_get_desc(Fn, PropKey) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} -> maps:find(PropKey, Props);
        _ -> error
    end.

fast_fn_has_prop(Fn, PropKey) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} -> maps:is_key(PropKey, Props);
        _ -> false
    end.

fast_fn_lookup_prop(Fn, PropKey, Recv) ->
    case fast_fn_get_desc(Fn, PropKey) of
        {ok, {v, Val}} -> {ok, Val};
        {ok, {desc, #{get := Getter}}} when Getter =/= undefined ->
            {ok, sunbeam_rt:call0(Getter, Recv)};
        {ok, {desc, #{value := Val}}} -> {ok, Val};
        {ok, {desc, _}} -> {ok, undefined};
        error -> error
    end.

fast_fn_define_prop(Fn, PropKey, DescMap) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => default_proto(function)};
        E -> E
    end,
    Props = maps:get(props, Entry),
    FinalDesc = case maps:find(PropKey, Props) of
        {ok, Old} -> {desc, maps:merge(normalize_desc(Old), DescMap)};
        error ->
            case (not maps:is_key(get, DescMap)) andalso (not maps:is_key(set, DescMap)) andalso
                 maps:get(writable, DescMap, true) =:= true andalso
                 maps:get(enumerable, DescMap, true) =:= true andalso
                 maps:get(configurable, DescMap, true) =:= true of
                true -> {v, maps:get(value, DescMap, undefined)};
                false -> {desc, DescMap}
            end
    end,
    fast_fn_put_entry(Fn, Entry#{props => Props#{PropKey => FinalDesc}}).

fast_fn_set_prop(Fn, PropKey, Val, Recv) ->
    Entry = case fast_fn_get_entry(Fn) of
        undefined -> #{props => #{}, proto => default_proto(function)};
        E -> E
    end,
    Props = maps:get(props, Entry),
    case maps:find(PropKey, Props) of
        {ok, {desc, #{set := Setter}}} when Setter =/= undefined ->
            sunbeam_rt:call1(Setter, Recv, Val),
            ok;
        {ok, {desc, #{get := _, set := undefined}}} ->
            ok;
        {ok, {desc, #{writable := false}}} ->
            ok;
        _ ->
            fast_fn_put_entry(Fn, Entry#{props => Props#{PropKey => {v, Val}}})
    end.

fast_fn_del_prop(Fn, PropKey) ->
    case fast_fn_get_entry(Fn) of
        #{props := Props} = Entry ->
            case maps:find(PropKey, Props) of
                error -> true;
                {ok, {desc, #{configurable := false}}} -> false;
                _ ->
                    fast_fn_put_entry(Fn, Entry#{props => maps:remove(PropKey, Props)}),
                    true
            end;
        _ ->
            true
    end.

is_array_index(I) when is_integer(I), I >= 0, I < 4294967295 ->
    {ok, I};
is_array_index(<<"0">>) ->
    {ok, 0};
is_array_index(<<C, _/binary>> = Bin) when C >= $1, C =< $9, byte_size(Bin) =< 10 ->
    try binary_to_integer(Bin) of
        I when I >= 0, I < 4294967295 -> {ok, I};
        _ -> false
    catch _:_ -> false
    end;
is_array_index(_) ->
    false.

%% UTF-16 length (AVX2 NIF fast path -> 1-slot process-dict cache for refc binaries -> SWAR/WTF-8)
string_utf16_len(<<>>) -> 0;
string_utf16_len(Bin) ->
    try sunbeam_nif:utf16_len(Bin)
    catch _:_ ->
        case cached_utf16_rep(Bin) of
            ascii -> byte_size(Bin);
            {utf16, U16} -> byte_size(U16) div 2
        end
    end.

cached_utf16_rep(Bin) when byte_size(Bin) >= 64 ->
    case erlang:get('$sunbeam_u16_cache') of
        {CachedBin, Rep} when CachedBin =:= Bin ->
            Rep;
        _ ->
            Rep = case is_ascii_swar(Bin) of
                      true -> ascii;
                      false -> {utf16, wtf8_to_utf16(Bin)}
                  end,
            erlang:put('$sunbeam_u16_cache', {Bin, Rep}),
            Rep
    end;
cached_utf16_rep(Bin) ->
    case is_ascii_swar(Bin) of
        true -> ascii;
        false -> {utf16, wtf8_to_utf16(Bin)}
    end.

is_ascii(Bin) when is_binary(Bin) ->
    try sunbeam_nif:is_ascii(Bin)
    catch error:_ -> is_ascii_swar(Bin)
    end.

is_ascii_swar(<<W:64/native-unsigned, Rest/binary>>) when (W band 16#8080808080808080) =:= 0 ->
    is_ascii_swar(Rest);
is_ascii_swar(<<W:64/native-unsigned, _/binary>>) ->
    _ = W, false;
is_ascii_swar(<<B, Rest/binary>>) when B < 128 ->
    is_ascii_swar(Rest);
is_ascii_swar(<<>>) ->
    true;
is_ascii_swar(_) ->
    false.

string_char_at(Bin, Idx) ->
    try sunbeam_nif:utf16_slice(Bin, Idx, Idx + 1) of
        <<>> -> undefined;
        Ch -> Ch
    catch _:_ ->
        case cached_utf16_rep(Bin) of
            ascii ->
                case Idx >= 0 andalso Idx < byte_size(Bin) of
                    true -> binary:part(Bin, Idx, 1);
                    false -> undefined
                end;
            {utf16, Utf16} ->
                Len = byte_size(Utf16) div 2,
                if
                    Idx < 0 orelse Idx >= Len -> undefined;
                    true ->
                        <<_:Idx/unit:16, CodeUnit:16/big-unsigned-integer, _/binary>> = Utf16,
                        utf16_unit_to_wtf8(CodeUnit)
                end
        end
    end.

wtf8_to_utf16(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf16) of
        Res when is_binary(Res) -> Res;
        _ -> wtf8_to_utf16_slow(Bin, [])
    end.

wtf8_to_utf16_slow(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
wtf8_to_utf16_slow(<<16#ED, B2, B3, Rest/binary>>, Acc) when B2 >= 16#A0, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    U = 16#D800 + ((B2 - 16#A0) bsl 6) + (B3 - 16#80),
    wtf8_to_utf16_slow(Rest, [<<U:16/big>> | Acc]);
wtf8_to_utf16_slow(<<CP/utf8, Rest/binary>>, Acc) ->
    Encoded = unicode:characters_to_binary([CP], utf8, utf16),
    wtf8_to_utf16_slow(Rest, [Encoded | Acc]);
wtf8_to_utf16_slow(<<B, Rest/binary>>, Acc) ->
    wtf8_to_utf16_slow(Rest, [<<B:16/big>> | Acc]).

utf16_unit_to_wtf8(U) when U >= 16#D800, U =< 16#DFFF ->
    <<16#ED, (16#A0 + ((U - 16#D800) bsr 6)), (16#80 + (U band 16#3F))>>;
utf16_unit_to_wtf8(U) ->
    <<U/utf8>>.
