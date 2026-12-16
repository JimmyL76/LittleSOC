#!/bin/sh
# usage: check_dump.sh <file.dump> <file.bin>
#
# fails the build if the program needs anything the cpu cannot do in hardware
# the cpu has mul only. no mulh, no divide, no libgcc, no memcpy or memset
# (a software multiply or a library call would inflate measurement #1 and
# make it measure the missing hardware instead of the gpu)
set -u
dump=$1
bin=$2
rc=0
tab=$(printf '\t')

# libgcc helpers and libc calls, as symbol names anywhere in the disassembly
if grep -nE '__(mul|div|udiv|mod|umod)(si|di)3|__mulsi3|\<(memset|memcpy|memmove|memcmp)\>' "$dump"; then
    echo "check_dump: FAIL, libgcc or libc call found (lines above)" >&2
    rc=1
fi

# m-extension instructions other than mul, matched in the mnemonic column
if grep -nE "${tab}(mulh|mulhsu|mulhu|div|divu|rem|remu)([[:space:]]|\$)" "$dump"; then
    echo "check_dump: FAIL, unsupported m-extension instruction found (lines above)" >&2
    rc=1
fi

# the image must fit i_mem. a larger file means a section landed outside rom
size=$(wc -c < "$bin")
if [ "$size" -gt 16384 ]; then
    echo "check_dump: FAIL, $bin is $size bytes, more than the 16384 byte i_mem" >&2
    rc=1
fi

muls=$(grep -cE "${tab}mul${tab}" "$dump")
if [ "$rc" -eq 0 ]; then
    echo "check_dump: OK ($size bytes, $muls mul instruction(s), no libgcc, no mulh or divide)"
fi
exit "$rc"
