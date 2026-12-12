#!/bin/bash
set -euo pipefail
set -f

if [[ $# -eq 0 ]]; then
    echo "Usage: $0 <mach-o> [<mach-o> ...]" >&2
    exit 2
fi

for binary in "$@"; do
    if [[ ! -f "$binary" ]]; then
        echo "Error: coverage check target is not a regular file: $binary" >&2
        exit 1
    fi
    arches_out=$(mktemp "${TMPDIR:-/tmp}/systemeq-lipo.XXXXXX")
    arches_err=$(mktemp "${TMPDIR:-/tmp}/systemeq-lipo-err.XXXXXX")
    if ! lipo -archs "$binary" >"$arches_out" 2>"$arches_err"; then
        echo "Error: lipo failed for $binary" >&2
        cat "$arches_err" >&2
        rm -f "$arches_out" "$arches_err"
        exit 1
    fi
    if [[ -s "$arches_err" ]]; then
        echo "Error: lipo diagnostics for $binary" >&2
        cat "$arches_err" >&2
        rm -f "$arches_out" "$arches_err"
        exit 1
    fi
    if [[ ! -s "$arches_out" ]]; then
        echo "Error: lipo returned no architectures for $binary" >&2
        rm -f "$arches_out" "$arches_err"
        exit 1
    fi
    arch_list=()
    while IFS= read -r line || [[ -n "$line" ]]; do
        for token in $line; do
            if [[ ! "$token" =~ ^[A-Za-z0-9_.]+$ ]]; then
                echo "Error: unexpected lipo architecture token '$token' for $binary" >&2
                rm -f "$arches_out" "$arches_err"
                exit 1
            fi
            arch_list+=("$token")
        done
    done < "$arches_out"
    rm -f "$arches_out" "$arches_err"
    if [[ ${#arch_list[@]} -eq 0 ]]; then
        echo "Error: lipo returned no architectures for $binary" >&2
        exit 1
    fi

    for arch in "${arch_list[@]}"; do
        listing=$(mktemp "${TMPDIR:-/tmp}/systemeq-otool.XXXXXX")
        diagnostics=$(mktemp "${TMPDIR:-/tmp}/systemeq-otool-err.XXXXXX")
        if ! otool -arch "$arch" -l "$binary" >"$listing" 2>"$diagnostics"; then
            echo "Error: otool failed for $binary ($arch)" >&2
            cat "$diagnostics" >&2
            cat "$listing" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        if [[ -s "$diagnostics" ]]; then
            echo "Error: otool diagnostics for $binary ($arch)" >&2
            cat "$diagnostics" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        if [[ ! -s "$listing" ]]; then
            echo "Error: otool returned no Mach-O listing for $binary ($arch)" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        if ! grep -Eq '^[[:space:]]*cmd[[:space:]]+LC_SEGMENT(_64)?[[:space:]]*$' "$listing" ||
           ! grep -Eq '^[[:space:]]*segname[[:space:]]+__TEXT[[:space:]]*$' "$listing"; then
            echo "Error: otool output is not a Mach-O load-command listing for $binary ($arch)" >&2
            head -20 "$listing" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        if ! marker="$(awk '
            $1 == "segname" && $2 == "__LLVM_COV" { print "found"; exit }
            $1 == "sectname" && $2 ~ /^__llvm_prf_/ { print "found"; exit }
        ' "$listing")"; then
            echo "Error: failed to inspect Mach-O listing for $binary ($arch)" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        if [[ -n "$marker" ]]; then
            echo "Error: code-coverage instrumentation found in $binary ($arch)" >&2
            rm -f "$listing" "$diagnostics"
            exit 1
        fi
        rm -f "$listing" "$diagnostics"
    done
    echo "OK: no code-coverage instrumentation in $binary (${#arch_list[@]} arch)"
done
