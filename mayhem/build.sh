#!/usr/bin/env bash
#
# mayhem/build.sh — builds uWebSockets' own libFuzzer harnesses (uWebSockets/fuzzing, the vendored
# C++ core of this addon) and the uWebSockets unit tests that mayhem/test.sh runs.
#
# Mirrors uWebSockets/fuzzing/Makefile's `oss-fuzz` rule, with the fleet's flags: the harness AND the
# uSockets C sources are compiled with $SANITIZER_FLAGS + $DEBUG_FLAGS (and SanCov), each harness is
# linked twice (libFuzzer + the standalone run-once driver), and LeakSanitizer is turned off at
# build time (mayhem/lsan_off.cc). Outputs: /mayhem/mayhem/out/<target>[-standalone] (gitignored).
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
U="$SRC/uWebSockets"
F="$U/fuzzing"
OUT="$SRC/mayhem/out"
OBJ="$OUT/obj"
mkdir -p "$OUT" "$OBJ" "$OUT/tests"

[ -f "$F/Http.cpp" ] || { echo "uWebSockets submodule missing (checkout with submodules: recursive)" >&2; exit 1; }

# helpers.h uses uint8_t without <cstdint> (fails on current libstdc++), hence -include cstdint.
# -fno-sanitize=function: uSockets stores C++ lambdas as `void (*)(us_internal_callback_t *)` and calls
# them through that type (loop.c us_internal_dispatch_ready_poll), which UBSan's `function` check flags on
# EVERY input of the Epoll* targets. Only that one check is relaxed; ASan and the rest of UBSan still halt.
COMMON="$SANITIZER_FLAGS -fno-sanitize=function $DEBUG_FLAGS -O1 -DLIBUS_NO_SSL"
CXXF="$COMMON -std=c++17 -include cstdint"
WRAPPED_SYSCALLS="-Wl,--wrap=getpeername,--wrap=sendto,--wrap=send,--wrap=recv,--wrap=read,--wrap=listen,--wrap=getaddrinfo,--wrap=freeaddrinfo,--wrap=setsockopt,--wrap=fcntl,--wrap=bind,--wrap=socket,--wrap=epoll_wait,--wrap=epoll_create1,--wrap=timerfd_settime,--wrap=close,--wrap=accept4,--wrap=eventfd,--wrap=timerfd_create,--wrap=epoll_ctl,--wrap=shutdown"

"$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$SRC/mayhem/lsan_off.cc" -o "$OBJ/lsan_off.o"
"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$OBJ/standalone_main.o"

# uSockets (epoll backend, no SSL), instrumented: the Epoll* harnesses drive the whole event loop.
USOBJS=()
for c in "$U"/uSockets/src/*.c "$U"/uSockets/src/eventing/*.c "$U"/uSockets/src/crypto/*.c; do
  o="$OBJ/us_$(basename "$c" .c).o"
  "$CC" $COMMON -fsanitize=fuzzer-no-link -std=c11 -I"$U/uSockets/src" -c "$c" -o "$o"
  USOBJS+=("$o")
done

# [LIBS=<static libs>] build_target <name> <source> <extra flags...>
build_target() {
  local name="$1" src="$2"; shift 2
  "$CXX" $CXXF "$@" "$src" "$OBJ/lsan_off.o" ${LIBS:-} $LIB_FUZZING_ENGINE -o "$OUT/$name"
  "$CXX" $CXXF "$@" "$src" "$OBJ/lsan_off.o" "$OBJ/standalone_main.o" ${LIBS:-} -o "$OUT/$name-standalone"
}

cd "$F"
for t in EpollHelloWorld AsyncEpollHelloWorld EpollEchoServer EpollEchoServerPubSub; do
  build_target "$t" "$t.cpp" $WRAPPED_SYSCALLS -DUWS_MOCK_ZLIB -I"$U/src" -I"$U/uSockets/src" "${USOBJS[@]}"
done
build_target Extensions        Extensions.cpp
build_target QueryParser       QueryParser.cpp
build_target MultipartParser   MultipartParser.cpp
build_target WebSocket         WebSocket.cpp -I"$U/uSockets/src"
build_target Http              Http.cpp
build_target HttpWithProxy     Http.cpp -DUWS_WITH_PROXY
# Real zlib (not upstream's -DUWS_MOCK_ZLIB stand-in, which replaces the whole inflate/deflate module
# with `return input`): the target exists to fuzz PerMessageDeflate.h's zlib streams.
ZLIB="${ZLIB_PREFIX:-/opt/toolchains/deps/zlib-1.3.1}"
LIBS="$ZLIB/lib/libz.a" build_target PerMessageDeflate PerMessageDeflate.cpp -I"$ZLIB/include"
build_target TopicTree         TopicTree.cpp

# uWebSockets' own unit tests (uWebSockets/tests/Makefile), with NORMAL flags (assert() enabled).
cd "$U/tests"
for t in Query ChunkedEncoding TopicTree HttpRouter BloomFilter ExtensionsNegotiator HttpParser; do
  "$CXX" -std=c++17 -O1 $COVERAGE_FLAGS "$t.cpp" -o "$OUT/tests/$t"
done
echo "build.sh: done"
