//! `sunbeam disasm <file.beam>`: disassemble a `.beam` file via OTP `beam_disasm:file/1`.

use std::path::Path;
use std::process::Command;

use anyhow::{Context, Result, bail};

use crate::erl::find_otp_tool;

/// Pretty-print the disassembly of a `.beam` file using Erlang/OTP's `beam_disasm:file/1`.
pub fn run_disasm(beam_file: &Path) -> Result<String> {
    if !beam_file.is_file() {
        bail!("BEAM file not found: {}", beam_file.display());
    }

    let erl = find_otp_tool("erl")?;
    let abs_path = beam_file
        .canonicalize()
        .unwrap_or_else(|_| beam_file.to_path_buf());
    let path_str = abs_path.to_string_lossy();

    let eval_code = r#"
[FilePath] = init:get_plain_arguments(),
case beam_disasm:file(FilePath) of
    {beam_file, Mod, Exports, Attrs, CompInfo, Functions} ->
        io:format("=== BEAM Module: ~p ===~n", [Mod]),
        io:format("Exports (~p): ~p~n", [length(Exports), Exports]),
        io:format("Attributes: ~p~n", [Attrs]),
        io:format("CompileInfo: ~p~n", [CompInfo]),
        io:format("~n--- Functions (~p) ---~n", [length(Functions)]),
        lists:foreach(
            fun({function, Name, Arity, Entry, Instrs}) ->
                io:format("~nfunction ~p/~p (entry label ~p):~n", [Name, Arity, Entry]),
                lists:foreach(
                    fun(Instr) ->
                        io:format("  ~p~n", [Instr])
                    end,
                    Instrs
                )
            end,
            Functions
        ),
        halt(0);
    {error, beam_lib, Reason} ->
        io:format(standard_error, "beam_disasm error: ~s~n", [beam_lib:format_error(Reason)]),
        halt(1);
    Other ->
        io:format(standard_error, "beam_disasm failed: ~p~n", [Other]),
        halt(1)
end.
"#;

    let output = Command::new(&erl)
        .arg("-noshell")
        .arg("-eval")
        .arg(eval_code)
        .arg("-extra")
        .arg(path_str.as_ref())
        .output()
        .with_context(|| format!("failed to run {}", erl.display()))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        bail!("beam_disasm failed: {}", stderr.trim());
    }

    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[test]
    fn test_disasm_otp_beam_file() {
        let erl = find_otp_tool("erl").unwrap();
        let out = Command::new(&erl)
            .arg("-noshell")
            .arg("-eval")
            .arg("io:format(\"~s\", [code:which(lists)]), halt().")
            .output()
            .unwrap();
        let lists_beam = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
        assert!(lists_beam.is_file(), "expected lists.beam at {lists_beam:?}");

        let dis = run_disasm(&lists_beam).expect("disasm lists.beam");
        assert!(dis.contains("=== BEAM Module: lists ==="));
        assert!(dis.contains("function map/2"));
    }
}
