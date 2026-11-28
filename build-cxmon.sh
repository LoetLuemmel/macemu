#!/bin/bash
# Build cxmon as a static library for the macOS x86_64 Basilisk II target.
set -u
cd "$(dirname "$0")"
B=BasiliskII/src; O=build-cxmon; mkdir -p $O
FL="-DUSE_XCODE=1 -arch x86_64 -mmacosx-version-min=10.13 -O2 -fwrapv -w -I cxmon/src -I cxmon/src/disass -I $B/MacOSX -I $B/CrossPlatform -I $B/include -I $B/Unix -I $B/uae_cpu"
ok=1
for f in mon mon_6502 mon_z80 mon_cmd mon_disass mon_ppc mon_lowmem; do
  clang++ -std=gnu++11 $FL -c cxmon/src/$f.cpp -o $O/$f.o 2>$O/$f.err || { ok=0; echo "FAIL $f"; head -8 $O/$f.err; }
done
for f in floatformat i386-dis m68k-dis m68k-opc; do
  clang -Wno-implicit-function-declaration -include stdlib.h $FL -c cxmon/src/disass/$f.c -o $O/$f.o 2>$O/$f.err || { ok=0; echo "FAIL $f"; head -8 $O/$f.err; }
done
[ $ok = 1 ] && rm -f $O/libcxmon.a && libtool -static -o $O/libcxmon.a $O/*.o && echo "built $O/libcxmon.a"
