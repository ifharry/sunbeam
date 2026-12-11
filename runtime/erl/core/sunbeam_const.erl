%%%-------------------------------------------------------------------
%%% @doc Stub module for JIT-compiled BEAM constant jump tables.
%%% At steady state after server startup, sunbeam_rt:compile_const_cache/0
%%% compiles hot literal-safe persistent_term snapshots into BeamAsm
%%% select_val clauses in this module (~10ns zero-alloc lookups).
%%% Any invalidation or reset/0 immediately restores this stub.
%%%-------------------------------------------------------------------
-module(sunbeam_const).

-export([
    ro/1,
    pc/1,
    rc/1,
    ra/1,
    fc/1,
    proto/1,
    ctor/1,
    compiled/0
]).

ro(_) -> undefined.
pc(_) -> undefined.
rc(_) -> '$sunbeam_cell_miss'.
ra(_) -> undefined.
fc(_) -> undefined.
proto(_) -> undefined.
ctor(_) -> undefined.
compiled() -> false.
