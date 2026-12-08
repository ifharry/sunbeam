-module(math_extern).

-export([
    fib/1,
    dot_product/2,
    stats/1,
    apply_twice/2,
    transform_list/2,
    describe_user/1
]).

fib(N) when is_integer(N), N >= 0 ->
    fib_acc(N, 0, 1).

fib_acc(0, A, _B) -> A;
fib_acc(N, A, B) -> fib_acc(N - 1, B, A + B).

dot_product(As, Bs) when is_list(As), is_list(Bs) ->
    lists:sum(lists:zipwith(fun(A, B) -> A * B end, As, Bs)).

stats(Nums) when is_list(Nums), length(Nums) > 0 ->
    Count = length(Nums),
    Sum = lists:sum(Nums),
    Max = lists:max(Nums),
    Min = lists:min(Nums),
    #{
        <<"count">> => Count,
        <<"sum">> => Sum,
        <<"min">> => Min,
        <<"max">> => Max,
        <<"avg">> => Sum / Count
    }.

apply_twice(Fn, X) when is_function(Fn, 1) ->
    Fn(Fn(X)).

transform_list(List, Fn) when is_list(List), is_function(Fn, 1) ->
    [Fn(E) || E <- List].

describe_user(#{<<"name">> := Name, <<"score">> := Score}) ->
    {ok, <<Name/binary, ":", (integer_to_binary(Score))/binary>>}.
