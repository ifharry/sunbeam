#!/usr/bin/env bash
# Build sunbeam_nif.so and sunbeam_nif.beam cleanly with -O3 -march=native -flto.
#
# Usage:
#   ./build_nif.sh [OUT_DIR] [--force]
#
# If OUT_DIR is omitted, outputs are placed next to this script (runtime/nif/).
# Incremental: skips rebuilding sunbeam_nif.so / sunbeam_nif.beam when already up to date.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="$SCRIPT_DIR"
FORCE=0

for arg in "$@"; do
    case "$arg" in
        --force|-f)
            FORCE=1
            ;;
        *)
            OUT_DIR="$arg"
            ;;
    esac
done

mkdir -p "$OUT_DIR"

SRC_C="$SCRIPT_DIR/sunbeam_nif.c"
SRC_ERL="$SCRIPT_DIR/sunbeam_nif.erl"
OUT_SO="$OUT_DIR/sunbeam_nif.so"
OUT_BEAM="$OUT_DIR/sunbeam_nif.beam"

# Locate Erlang tools
export PATH="/home/harry/.local/bin:$PATH"
ERL_BIN="${ERL:-$(command -v erl || true)}"
ERLC_BIN="${ERLC:-$(command -v erlc || true)}"
CC_BIN="${CC:-$(command -v cc || command -v gcc || command -v clang || true)}"

if [[ -z "$ERL_BIN" || -z "$ERLC_BIN" ]]; then
    echo "error: erl / erlc not found in PATH" >&2
    exit 1
fi
if [[ -z "$CC_BIN" ]]; then
    echo "error: C compiler (cc/gcc/clang) not found in PATH" >&2
    exit 1
fi

NEED_SO=0
if [[ "$FORCE" -eq 1 || ! -f "$OUT_SO" || "$SRC_C" -nt "$OUT_SO" || "$SCRIPT_DIR/build_nif.sh" -nt "$OUT_SO" ]]; then
    NEED_SO=1
fi

NEED_BEAM=0
if [[ "$FORCE" -eq 1 || ! -f "$OUT_BEAM" || "$SRC_ERL" -nt "$OUT_BEAM" ]]; then
    NEED_BEAM=1
fi

if [[ "$NEED_SO" -eq 1 ]]; then
    ERL_INCLUDE_DIR="$("$ERL_BIN" -noshell -eval 'io:format("~s", [filename:join([code:root_dir(), "usr", "include"])]), halt().')"
    if [[ ! -f "$ERL_INCLUDE_DIR/erl_nif.h" ]]; then
        echo "error: erl_nif.h not found in $ERL_INCLUDE_DIR" >&2
        exit 1
    fi

    EXTRA_CFLAGS=""
    EXTRA_LDFLAGS=""
    EXTRA_LIBS="-lssl -lcrypto -lz"
    if [[ "$(uname -s)" == "Darwin" ]]; then
        EXTRA_LDFLAGS="-undefined dynamic_lookup"
        if command -v brew >/dev/null 2>&1; then
            OSSL_PREFIX="$(brew --prefix openssl@3 2>/dev/null || brew --prefix openssl 2>/dev/null || true)"
            if [[ -n "$OSSL_PREFIX" && -d "$OSSL_PREFIX/include" ]]; then
                EXTRA_CFLAGS="-I$OSSL_PREFIX/include"
                EXTRA_LDFLAGS="$EXTRA_LDFLAGS -L$OSSL_PREFIX/lib"
                if [[ -d "$OSSL_PREFIX/lib/pkgconfig" ]]; then
                    export PKG_CONFIG_PATH="$OSSL_PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
                fi
            fi
        fi
    fi
    if command -v pkg-config >/dev/null 2>&1; then
        PKG_CFLAGS="$(pkg-config --cflags openssl zlib 2>/dev/null || true)"
        PKG_LIBS="$(pkg-config --libs openssl zlib 2>/dev/null || true)"
        if [[ -n "$PKG_CFLAGS" ]]; then EXTRA_CFLAGS="$PKG_CFLAGS"; fi
        if [[ -n "$PKG_LIBS" ]]; then EXTRA_LIBS="$PKG_LIBS"; fi
    fi

    TMP_SO="$OUT_SO.tmp.$$"
    # shellcheck disable=SC2086
    "$CC_BIN" -O3 -march=native -flto=auto -shared -fPIC \
        -Wall -Wextra -Werror \
        -I"$ERL_INCLUDE_DIR" $EXTRA_CFLAGS \
        "$SRC_C" -o "$TMP_SO" $EXTRA_LDFLAGS $EXTRA_LIBS
    mv -f "$TMP_SO" "$OUT_SO"
fi

if [[ "$NEED_BEAM" -eq 1 ]]; then
    "$ERLC_BIN" -Wall -Werror -o "$OUT_DIR" "$SRC_ERL"
fi
