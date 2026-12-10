#!/usr/bin/env escript
%%! -noshell

%% Verifies that every .beam file in the given directory is genuine OTP 29 BEAM bytecode:
%% 1. Raw FOR1/BEAM magic header
%% 2. beam_lib:chunks/2 succeeds
%% 3. beam_disasm:file/1 succeeds
%% 4. code:load_binary/3 passes OTP 29's beam_validator
%% 5. sunbeam$mod$* modules export required sunbeam ABI entrypoints

main([Dir]) ->
    Files = filelib:wildcard(filename:join(Dir, "*.beam")),
    case Files of
        [] ->
            io:format(standard_error, "ERROR: no .beam files found in ~s~n", [Dir]),
            halt(1);
        _ ->
            TsCount = lists:foldl(fun(F, Acc) ->
                verify_file(F),
                Base = filename:basename(F),
                case lists:prefix("sunbeam$mod$", Base) of
                    true -> Acc + 1;
                    false -> Acc
                end
            end, 0, lists:sort(Files)),
            io:format("BEAM VERIFIED: ~p total .beam files (~p compiled TS/JS modules) in ~s~n",
                      [length(Files), TsCount, Dir]),
            case TsCount of
                0 ->
                    io:format(standard_error, "ERROR: expected at least 1 sunbeam$mod$*.beam file in ~s~n", [Dir]),
                    halt(1);
                _ ->
                    halt(0)
            end
    end;
main(_) ->
    io:format(standard_error, "Usage: verify_beam.escript <beam_dir>~n", []),
    halt(1).

verify_file(File) ->
    {ok, Bin} = file:read_file(File),
    case Bin of
        <<"FOR1", Size:32/big, "BEAM", Rest/binary>> when byte_size(Rest) + 4 =:= Size ->
            ok;
        _ ->
            io:format(standard_error, "FAIL [magic]: ~s is not a valid IFF FOR1/BEAM file~n", [File]),
            halt(1)
    end,
    case beam_lib:chunks(File, [atoms, exports, imports, "Code"]) of
        {ok, {Mod, Chunks}} ->
            case beam_disasm:file(File) of
                {beam_file, Mod, Exports, _Attr, _CompInfo, Code} when is_list(Code), length(Code) > 0 ->
                    verify_ts_exports(File, Mod, Exports),
                    case code:load_binary(Mod, File, Bin) of
                        {module, Mod} ->
                            code:purge(Mod),
                            code:delete(Mod),
                            _ = Chunks,
                            ok;
                        Err ->
                            io:format(standard_error, "FAIL [beam_validator/load_binary]: ~s -> ~p~n", [File, Err]),
                            halt(1)
                    end;
                Other ->
                    io:format(standard_error, "FAIL [beam_disasm]: ~s -> ~p~n", [File, Other]),
                    halt(1)
            end;
        Err ->
            io:format(standard_error, "FAIL [beam_lib:chunks]: ~s -> ~p~n", [File, Err]),
            halt(1)
    end.

verify_ts_exports(File, Mod, Exports) ->
    ModStr = atom_to_list(Mod),
    case lists:prefix("sunbeam$mod$", ModStr) of
        true ->
            ExportSet = [{F, A} || {F, A, _Label} <- Exports],
            Required = [
                {'__sunbeam_init', 0},
                {'__sunbeam_exports', 0},
                {'__sunbeam_main', 0},
                {module_info, 0},
                {module_info, 1}
            ],
            Missing = [R || R <- Required, not lists:member(R, ExportSet)],
            case Missing of
                [] -> ok;
                _ ->
                    io:format(standard_error, "FAIL [ABI exports]: ~s missing ~p~n", [File, Missing]),
                    halt(1)
            end;
        false ->
            ok
    end.
