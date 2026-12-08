-module(kv_server).
-behaviour(gen_server).

-export([
    start_link/0,
    put/3,
    get/2,
    delete/2,
    keys/1,
    size/1,
    stop/1
]).

-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    terminate/2
]).

start_link() ->
    gen_server:start_link(?MODULE, #{}, []).

put(Pid, Key, Value) ->
    gen_server:call(Pid, {put, Key, Value}).

get(Pid, Key) ->
    gen_server:call(Pid, {get, Key}).

delete(Pid, Key) ->
    gen_server:call(Pid, {delete, Key}).

keys(Pid) ->
    gen_server:call(Pid, keys).

size(Pid) ->
    gen_server:call(Pid, size).

stop(Pid) ->
    gen_server:stop(Pid).

init(State) ->
    {ok, State}.

handle_call({put, Key, Value}, _From, State) ->
    {reply, ok, maps:put(Key, Value, State)};
handle_call({get, Key}, _From, State) ->
    case maps:find(Key, State) of
        {ok, Val} -> {reply, {ok, Val}, State};
        error -> {reply, not_found, State}
    end;
handle_call({delete, Key}, _From, State) ->
    {reply, ok, maps:remove(Key, State)};
handle_call(keys, _From, State) ->
    {reply, lists:sort(maps:keys(State)), State};
handle_call(size, _From, State) ->
    {reply, maps:size(State), State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    ok.
