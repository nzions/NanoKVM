#!/bin/bash
#
# Build the NanoKVM riscv64 release on forge, without docker.
#
# Entry point of the `build` profile in .build.json. It runs inside forge's
# `c` build image (nzions/fleet containers/forge-c, forge-c >= 1.26) as an
# unprivileged user, with the source at /work/tree (read-only for our purposes),
# HOME=/work/home and the artifacts share at /artifacts (rw).
#
# The caller says exactly what to build. FORGE_SCOPE (forge_build scope=[...]) is one or
# more of the entries below, separated by spaces; there is no default and no "all":
#   target/release     the whole release, published to /artifacts/<version>/
#   target/server      NanoKVM-Server (riscv64); builds libs first, the link needs them
#   target/kvm-system  the kvm_system daemon
#   target/libs        libkvm.so, libkvm_mmf.so and the 12 MMF libraries they need
#   target/web         web/dist
#   target/emu         the qemu emulator files (the release's emu/ directory)
#   scripts            the first-boot SD image (scripts/forge-sdimage.sh); only on its own
# Every partial target is published to /artifacts/partial/<commit>/<target>/ with a
# SHA256SUMS, never into a release directory. An empty scope, "all" or an unknown entry
# is refused with exit 2 before anything is built.
#
# It performs the same steps `make release` runs in the docker builder image:
#   1. scripts/build-in-container.sh   kvm_system, libkvm.so, NanoKVM-Server
#   2. web: pnpm install --frozen-lockfile && pnpm build
#   3. scripts/package.sh <version>    nanokvm_<ver>.tar.gz + latest.json
# plus an evidence bundle of the binaries and toolchain (published as <version>/evidence/,
# not packaged; scripts/binprint.sh), and then publishes the result to /artifacts/<version>/.
# MaixCDK is not used at all: the build fails if $HOME/MaixCDK exists, if the environment
# points into a MaixCDK tree, or if the build log shows a download or a MaixCDK path.
# Everything is written under $HOME (a private copy of the tree) and /artifacts.
#
# The toolchains are baked into the image at fixed paths and are NOT on its
# default PATH (they are opt-in); this script puts them on PATH for this run:
#   /opt/go-nanokvm         Go 1.26.0 (the pin of docker/Dockerfile)
#   /opt/sg2002/host-tools  Sophgo riscv64-linux-musl gcc (cgo for the server)
#   /opt/node               Node 22 + pnpm 11 (web/)

#
# VERSION (first match wins):
#   1. $NANOKVM_VERSION                       explicit override
#   2. an exact numeric git tag on HEAD       how upstream releases are cut
#                                             (create-tag.yml tags MAJOR.MINOR.PATCH)
#   3. the newest "## X.Y.Z" heading of CHANGELOG.md
# The repo has no VERSION file; the version is baked into the package
# (/kvmapp/version, latest.json) and package.sh accepts MAJOR.MINOR.PATCH only.
#
# Signing is NOT done here: the device refuses a package without a razor-os
# updatesig envelope. The script ends by printing the sha256 and the name to
# sign; see scripts/README.md.

set -eu
set -o pipefail

SRC="$(cd "$(dirname "$0")/.." && pwd)"
ARTIFACTS="${ARTIFACTS_DIR:-/artifacts}"

# --- what to build -------------------------------------------------------------
# Decided, or refused, before anything else runs.
TARGET_NAMES="release server kvm-system libs web emu"
refuse() {
    {
        echo "[forge-build] REFUSED: $*"
        echo "[forge-build] valid scope entries (combine target/ entries freely):"
        for t in $TARGET_NAMES; do echo "[forge-build]   target/$t"; done
        echo "[forge-build]   scripts (the SD image; only on its own)"
    } >&2
    exit 2
}

SCOPE="${FORGE_SCOPE:-}"
# scope `scripts` (forge_build repo=nanokvm scope=["scripts"]) is not the release: it
# builds the Cube's first-boot microSD image with our kernel (scripts/forge-sdimage.sh)
if [ "$SCOPE" = scripts ]; then
    exec bash "$SRC/scripts/forge-sdimage.sh"
fi
case "$SCOPE" in
    *$'\n'*) refuse "FORGE_SCOPE holds a newline" ;;
esac
read -r -a entries <<< "$SCOPE" || true
[ "${#entries[@]}" -gt 0 ] || refuse "FORGE_SCOPE is empty: say what to build"

# TARGETS: the requested names, each once, space-separated with a space at both ends.
TARGETS=" "
for e in "${entries[@]}"; do
    case "$e" in
        all) refuse "scope \"all\" is not accepted: a whole release has its own name, target/release" ;;
        scripts) refuse "\"scripts\" cannot be combined with other entries: request it alone" ;;
        target/release|target/server|target/kvm-system|target/libs|target/web|target/emu) t="${e#target/}" ;;
        *) refuse "unknown scope entry '$e'" ;;
    esac
    case "$TARGETS" in
        *" $t "*) ;;
        *) TARGETS="$TARGETS$t " ;;
    esac
done
wants() { case "$TARGETS" in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

RELEASE=
if wants release; then RELEASE=1; fi
PARTIALS=
for t in $TARGETS; do
    [ "$t" = release ] || PARTIALS="$PARTIALS $t"
done
if [ -n "$PARTIALS" ]; then
    [[ "${FORGE_COMMIT:-}" =~ ^[0-9a-f]{7,64}$ ]] \
        || refuse "a partial build is published under its commit, and FORGE_COMMIT is not a commit sha ('${FORGE_COMMIT:-}')"
fi

# What has to be built. A release needs everything.
NEED_LIBS='' NEED_KVM_SYSTEM='' NEED_SERVER='' NEED_WEB='' NEED_EMU='' NEED_TOOLS=''
if [ -n "$RELEASE" ] || wants libs; then NEED_LIBS=1; fi
if [ -n "$RELEASE" ] || wants kvm-system; then NEED_KVM_SYSTEM=1; fi
if [ -n "$RELEASE" ] || wants server; then NEED_SERVER=1 NEED_LIBS=1; fi
if [ -n "$RELEASE" ] || wants web; then NEED_WEB=1; fi
# kvmgpio (a tool) is packaged in the release and copied into emu/.
if [ -n "$RELEASE" ] || wants emu; then NEED_EMU=1 NEED_TOOLS=1; fi
NATIVE="$NEED_LIBS$NEED_KVM_SYSTEM$NEED_TOOLS"

GO_ROOT=/opt/go-nanokvm
HOST_TOOLS_BIN=/opt/sg2002/host-tools/gcc/riscv64-linux-musl-x86_64/bin
NODE_ROOT=/opt/node

die() {
    echo "[forge-build] ERROR: $*" >&2
    exit 1
}

log() {
    echo "[forge-build] $*"
}

# e_machine 243 = riscv64, as scripts/package.sh checks what it packages.
require_riscv64() {
    [ -f "$1" ] || die "$1 was not built"
    [ "$(od -An -tx1 -N4 "$1" | tr -d ' \n')" = 7f454c46 ] \
        && [ "$(od -An -tu1 -j18 -N1 "$1" | tr -d ' \n')" = 243 ] || die "$1 is not a riscv64 ELF"
}

# --- environment ---------------------------------------------------------------
[ -n "${HOME:-}" ] || die "HOME is unset"
case "$HOME" in
    /|"") die "HOME is '$HOME'; refusing to build into the filesystem root" ;;
esac
[ "$(id -u)" -ne 0 ] || die "refusing to run as root"

for path in "$GO_ROOT/bin/go" "$HOST_TOOLS_BIN/riscv64-unknown-linux-musl-gcc" \
            "$NODE_ROOT/bin/node" "$NODE_ROOT/bin/pnpm"; do
    [ -e "$path" ] || die "$path is missing: this is not forge-c >= 1.26 (the image carrying the NanoKVM toolchains)"
done
for tool in patchelf python3 openssl cmake git tar gzip; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is missing from the build image"
done

# Opt-in toolchains, in front of the image defaults. GOTOOLCHAIN=local: never let
# go fetch a toolchain; the pinned one is the build.
export PATH="$GO_ROOT/bin:$HOST_TOOLS_BIN:$NODE_ROOT/bin:$PATH"
export GOTOOLCHAIN=local
export CI=true

# --- version -------------------------------------------------------------------
changelog_version() {
    awk '/^## [0-9]+\.[0-9]+\.[0-9]+ / { print $2; exit }' "$SRC/CHANGELOG.md"
}

VERSION="${NANOKVM_VERSION:-}"
VERSION_SOURCE="NANOKVM_VERSION"
if [ -z "$VERSION" ] && [ -e "$SRC/.git" ]; then
    VERSION="$(git -C "$SRC" tag --points-at HEAD 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
    VERSION_SOURCE="git tag at HEAD"
fi
if [ -z "$VERSION" ]; then
    VERSION="$(changelog_version)"
    VERSION_SOURCE="CHANGELOG.md"
fi
printf '%s' "$VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
    || die "no MAJOR.MINOR.PATCH version found (got '$VERSION' from $VERSION_SOURCE)"
log "version $VERSION (from $VERSION_SOURCE); commit ${FORGE_COMMIT:-unknown}"
log "scope:$TARGETS"
if wants server && [ -z "$RELEASE" ]; then
    log "target/server: NanoKVM-Server links libkvm.so (server/common/kvm_vision.go), so the libraries"
    log "target/server: are built first (middleware, MMF set, libkvm_mmf.so, libkvm.so). Only the server is"
    log "target/server: published; ask for target/libs too to get them."
fi

# Reproducible archive timestamps. package.sh takes the last commit time from git;
# a tree copied without .git would fall back to epoch 0, so use the release date
# the CHANGELOG records for this version instead.
if [ -z "${SOURCE_DATE_EPOCH:-}" ] && ! git -C "$SRC" log -1 --format=%ct >/dev/null 2>&1; then
    changelog_date="$(awk -v v="$VERSION" '$1 == "##" && $2 == v { gsub(/[()]/, "", $3); print $3; exit }' "$SRC/CHANGELOG.md")"
    if [ -n "$changelog_date" ] && SOURCE_DATE_EPOCH="$(date -u -d "$changelog_date" +%s 2>/dev/null)"; then
        export SOURCE_DATE_EPOCH
    else
        unset SOURCE_DATE_EPOCH
    fi
fi

# --- MaixCDK is gone: refuse to build if anything of it is in reach ------------------
# Fail closed. No MaixCDK checkout under HOME, and no MaixCDK tree on PATH, VIRTUAL_ENV or
# anywhere else in the environment (the image still carries /opt/maixcdk; this build does
# not touch it).
if [ -e "$HOME/MaixCDK" ]; then
    die "$HOME/MaixCDK exists: this build does not use MaixCDK (fail closed)"
fi
env_hits="$(env | command grep -iE 'maixcdk' | cut -d= -f1 | tr '\n' ' ' || true)"
if [ -n "$env_hits" ]; then
    die "the environment references MaixCDK (fail closed): $env_hits"
fi

# --- private working copy ------------------------------------------------------
# The build writes into the tree (dist/ and kvmapp/ in the source), so it gets a private
# copy under HOME.
WORK_NANOKVM="$HOME/NanoKVM"
case "$WORK_NANOKVM" in
    "$HOME"/*) rm -rf "$WORK_NANOKVM" ;;
    *) die "refusing to clear $WORK_NANOKVM outside HOME" ;;
esac
log "copying the source tree under $HOME"
cp -a "$SRC" "$WORK_NANOKVM"
chmod -R u+rwX "$WORK_NANOKVM"

# The image's Sophgo cross compiler (resolved, no symlinks).
TOOLCHAIN_BIN="$(cd "$HOST_TOOLS_BIN" && pwd -P)" || die "$HOST_TOOLS_BIN is missing from the image"
[ -x "$TOOLCHAIN_BIN/riscv64-unknown-linux-musl-gcc" ] || die "$TOOLCHAIN_BIN/riscv64-unknown-linux-musl-gcc is not executable"

# From here to the abicheck is what libkvm_mmf/libkvm (and so the server) compile
# against; a scope that builds neither skips it. (Blocks are not re-indented.)
if [ -n "$NEED_LIBS" ]; then
# --- pinned middleware source ----------------------------------------------------
# scpcom/sophgo-middleware @ 4e231ef5967f from the artifacts share, sha256-checked,
# fail closed (scripts/fetch-middleware.sh). Fetched first so a missing or wrong
# mirror stops the build before the long SDK compile. Landed at a fixed path.
MW_SRC="$HOME/mw-src/sophgo-middleware-4e231ef"
log "fetching the pinned middleware source (4e231ef5967f)"
NANOKVM_SRC_MIRROR="$ARTIFACTS/src" bash "$WORK_NANOKVM/scripts/fetch-middleware.sh" "$MW_SRC"
[ "$(cat "$MW_SRC/.pin")" = 4e231ef5967f8f7d77cecd65d9e2052a6f92f18c ] || die "$MW_SRC does not carry the pin"

# --- the open MMF libraries, built from that pin ---------------------------------------
# libsys libcvi_bin libvpu libvenc libvdec libini from the pin's own make files, plus the
# pin's closed ISP/3A blobs; closure-checked (NEEDED + undefined symbols). The kvm_mmf CMake
# links ONLY this directory (scripts/build-mmf.sh), nothing from MaixCDK's v2/lib.
MMF_OUT="$HOME/mmf-out"
log "building the MMF libraries from the pinned source"
NANOKVM_SRC_MIRROR="$ARTIFACTS/src" bash "$WORK_NANOKVM/scripts/build-mmf.sh" "$MW_SRC" "$MMF_OUT"
export NANOKVM_MIDDLEWARE_SRC="$MW_SRC"
export NANOKVM_MMF_LIB="$MMF_OUT/lib"
NANOKVM_MMF_UAPI="$(cat "$MMF_OUT/uapi")"
export NANOKVM_MMF_UAPI

# --- ABI check of the pinned middleware against the 7.3 kernel uapi headers -----------
# tools/abicheck, on the pin and on the two osdrv header trees build-mmf.sh already
# extracted (sha256-checked there; no second fetch). Fails closed: a missing tool is an
# error, never a skip, and so is any mismatch not in tools/abicheck/allow.txt (each entry
# carries its reason; an entry that no longer differs fails too). The riscv64 musl cross
# gcc does the layout/syntax/mirror stages (target-accurate); probe.c is EXECUTED, so it
# is built with the image's host cc (the structs are LP64 on both).
log "abicheck: pinned middleware vs the 7.3 osdrv uapi headers"
for tool in cc readelf awk comm sort; do
    command -v "$tool" >/dev/null 2>&1 || die "abicheck needs '$tool', which the build image lacks (a skipped check is a failed one)"
done
ABI_OUT="$HOME/abicheck-out"
rm -rf "$ABI_OUT"
CC=riscv64-unknown-linux-musl-gcc sh "$WORK_NANOKVM/tools/abicheck/abicheck.sh" \
    --osdrv-v2 "$MMF_OUT/osdrv-v2/interdrv/v2" --osdrv-v1 "$MMF_OUT/osdrv-v1/interdrv" \
    --mw-4e231ef "$MW_SRC" --probe-cc cc \
    --kvm-src "$WORK_NANOKVM/support/sg2002/additional/kvm_mmf/src/kvm_mmf.cpp" \
    --allow "$WORK_NANOKVM/tools/abicheck/allow.txt" --out "$ABI_OUT" \
    || die "abicheck found an ABI mismatch between the pinned middleware and the 7.3 kernel headers (see above)"


fi # NEED_LIBS

if [ -n "$NATIVE" ]; then
# The steps of build-in-container.sh this scope needs (a release passes none: all of
# them) and the maixlite CMake projects they configure.
STEPS=()
PROJECTS=
if [ -n "$NEED_KVM_SYSTEM" ]; then STEPS+=(kvm_system); PROJECTS="kvm_system"; fi
if [ -n "$NEED_LIBS" ]; then STEPS+=(libs); PROJECTS="$PROJECTS kvm_vision_test"; fi
if [ -n "$NEED_TOOLS" ]; then STEPS+=(tools); fi
if [ -n "$NEED_SERVER" ]; then STEPS+=(server); fi
if [ -n "$RELEASE" ]; then STEPS=(); fi

# --- riscv64 artifacts (what `make release-build` runs in the builder image) ---
# build-in-container.sh needs HOME == $BUILD_HOME.
log "building riscv64 artifacts (${STEPS[*]:-kvm_system, libkvm.so, NanoKVM-Server})"
export BUILD_HOME="$HOME"
# Ask CMake (3.17+, from the environment) for compile_commands.json in every project; it
# changes no flag, only writes the file for the evidence bundle below.
export CMAKE_EXPORT_COMPILE_COMMANDS=ON
# kvm_system, libkvm_mmf.so and libkvm.so are built by support/sg2002/maixlite, in these two
# CMake build trees and with the image's compiler.
MAIXLITE_BUILD="$HOME/maixlite-build"
MAIXLITE_LIBS_BUILD="$HOME/maixlite-libs-build"
export MAIXLITE_BUILD MAIXLITE_LIBS_BUILD MAIXLITE_TOOLCHAIN_BIN="$TOOLCHAIN_BIN"
# The CMake build tree of a project (the golden flag files keep the project names).
proj_bdir() {
    case "$1" in
        kvm_system) printf '%s' "$MAIXLITE_BUILD" ;;
        kvm_vision_test) printf '%s' "$MAIXLITE_LIBS_BUILD" ;;
        *) die "proj_bdir: unknown project '$1'" ;;
    esac
}
# The compiler CMake settled on (CMakeCache.txt has no CMAKE_<LANG>_COMPILER here: MaixCDK
# sets it in a variable): "set(CMAKE_<LANG>_COMPILER "<path>")" in CMake<LANG>Compiler.cmake.
cmake_compiler() {
    sed -n "s#^set(CMAKE_$2_COMPILER \"\\(.*\\)\")\$#\\1#p" "$1"/CMakeFiles/*/CMake"$2"Compiler.cmake | command grep .
}
BUILD_LOG="$HOME/build.log"
bash "$WORK_NANOKVM/scripts/build-in-container.sh" ${STEPS[@]+"${STEPS[@]}"} 2>&1 | tee "$BUILD_LOG"
unset CMAKE_EXPORT_COMPILE_COMMANDS

# --- the build fetched nothing and touched no MaixCDK -------------------------------------
# Fail closed: the build log must show both maixlite stagings, no download line, and no
# MaixCDK path or command; and no MaixCDK checkout may have appeared under HOME.
log "check: nothing downloaded, no MaixCDK"
[ -s "$BUILD_LOG" ] || die "check: the build log is empty, so the download check could not see anything"
if [ -n "$NEED_KVM_SYSTEM" ] && ! command grep -q '^\[maixlite\] kvm_system staged' "$BUILD_LOG"; then
    die "check: the build log has no maixlite kvm_system staging line: the log is not the build's"
fi
if [ -n "$NEED_LIBS" ] && ! command grep -q '^\[maixlite\] libkvm_mmf.so and libkvm.so staged' "$BUILD_LOG"; then
    die "check: the build log has no maixlite libraries staging line: the log is not the build's"
fi
if command grep -n 'Downloading' "$BUILD_LOG"; then
    die "check: the build downloaded something (lines above)"
fi
if command grep -nEi '/opt/maixcdk|/MaixCDK|maixcdk build|Toolchain for platform maixcam' "$BUILD_LOG"; then
    die "check: the build log references MaixCDK (lines above)"
fi
if [ -e "$HOME/MaixCDK" ]; then
    die "check: $HOME/MaixCDK appeared during the build"
fi
log "check: maixlite builds staged (${PROJECTS:-none in this scope}), no download and no MaixCDK line in $BUILD_LOG ($(wc -l < "$BUILD_LOG") lines)"

log "check: the compilers the builds used resolve to /opt/sg2002/host-tools"
for proj in $PROJECTS; do
    for var in C CXX; do
        cc="$(cmake_compiler "$(proj_bdir "$proj")" "$var")" || die "check: $proj: no CMAKE_${var}_COMPILER in the build's CMake${var}Compiler.cmake"
        real="$(realpath "$cc")" || die "check: $cc does not resolve"
        case "$real" in
            /opt/sg2002/host-tools/*) ;;
            *) die "check: $proj CMAKE_${var}_COMPILER $cc resolves to $real, not /opt/sg2002/host-tools" ;;
        esac
        log "check: $proj CMAKE_${var}_COMPILER = $cc -> $real"
    done
done
# --- evidence bundle: what was built, and with what ---------------------------------
# A fingerprint of each binary (scripts/binprint.sh), the compile and link flags CMake
# generated for kvm_system and kvm_vision_test, and the compilers used. Published next to
# the package as <version>/evidence/. Not part of the OTA tarball; a missing piece of the
# bundle fails the build.
EVIDENCE="$HOME/evidence"
rm -rf "$EVIDENCE"
mkdir -p "$EVIDENCE/binaries" "$EVIDENCE/flags" "$EVIDENCE/toolchain"
log "evidence: fingerprinting the built binaries"
BINS=()
GOLDEN_BINS=()
if [ -n "$NEED_KVM_SYSTEM" ]; then
    BINS+=("$WORK_NANOKVM/kvmapp/kvm_system/kvm_system")
    GOLDEN_BINS+=(kvm_system)
fi
if [ -n "$NEED_LIBS" ]; then
    BINS+=("$WORK_NANOKVM/kvmapp/server/dl_lib/libkvm.so" "$WORK_NANOKVM/kvmapp/server/dl_lib/libkvm_mmf.so")
    GOLDEN_BINS+=(libkvm.so libkvm_mmf.so)
fi
if [ -n "$NEED_SERVER" ]; then BINS+=("$WORK_NANOKVM/server/NanoKVM-Server"); fi
for bin in ${BINS[@]+"${BINS[@]}"}; do
    bash "$WORK_NANOKVM/scripts/binprint.sh" "$bin" "$EVIDENCE/binaries" || die "binprint failed on $bin"
done
# Hold the three binaries to the 2.6.38 golden ABI manifest (tools/binabi); all three are built
# by maixlite. A release checks all of them; a partial build checks the ones it built.
if [ -n "$RELEASE" ]; then GOLDEN_BINS=(); fi
if [ -n "$RELEASE$NEED_KVM_SYSTEM$NEED_LIBS" ]; then
    bash "$WORK_NANOKVM/tools/binabi/check.sh" "$EVIDENCE/binaries" ${GOLDEN_BINS[@]+"${GOLDEN_BINS[@]}"} \
        || die "binabi: ABI differs from the golden manifest"
fi

# The rest of the bundle is published with a release only.
if [ -n "$RELEASE" ]; then

# Paths in the generated build files carry this build's HOME; replace them so two builds
# diff cleanly.
norm_paths() {
    sed -e "s#$WORK_NANOKVM#@NANOKVM@#g" \
        -e "s#$MW_SRC#@MIDDLEWARE@#g" -e "s#$MMF_OUT#@MMF_OUT@#g" -e "s#$HOME#@HOME@#g"
}
log "evidence: compile and link flags of the maixlite projects"
for proj in kvm_system kvm_vision_test; do
    bdir="$(proj_bdir "$proj")"
    [ -d "$bdir" ] || die "$bdir is missing: $proj was built elsewhere?"
    fdir="$EVIDENCE/flags/$proj"
    mkdir -p "$fdir"
    nflags=0
    nlink=0
    # The generator is Unix Makefiles: flags.make carries the defines, includes and flags
    # of each target, link.txt its link line.
    while IFS= read -r f; do
        rel="${f#"$bdir"/}"
        norm_paths < "$f" > "$fdir/$(printf '%s' "$rel" | tr '/' '%')"
        case "$f" in
            */flags.make) nflags=$((nflags + 1)) ;;
            */link.txt) nlink=$((nlink + 1)) ;;
        esac
    done < <(find "$bdir" -type f \( -name flags.make -o -name link.txt -o -name CMakeCache.txt \) | LC_ALL=C sort)
    [ "$nflags" -gt 0 ] || die "$proj: no flags.make under $bdir"
    [ "$nlink" -gt 0 ] || die "$proj: no link.txt under $bdir"
    [ -s "$bdir/CMakeCache.txt" ] || die "$proj: no CMakeCache.txt in $bdir"
    if [ -s "$bdir/compile_commands.json" ]; then
        norm_paths < "$bdir/compile_commands.json" > "$fdir/compile_commands.json"
        log "evidence: $proj: $nflags flags.make, $nlink link.txt, compile_commands.json"
    else
        log "evidence: $proj: $nflags flags.make, $nlink link.txt, NO compile_commands.json (CMAKE_EXPORT_COMPILE_COMMANDS was not honoured)"
    fi
done

log "evidence: the toolchain the builds compiled with"
{
    for proj in kvm_system kvm_vision_test; do
        for var in C CXX; do
            cc="$(cmake_compiler "$(proj_bdir "$proj")" "$var")"
            printf '%s CMAKE_%s_COMPILER %s -> %s\n' "$proj" "$var" "$cc" "$(realpath "$cc")"
        done
    done
} > "$EVIDENCE/toolchain/compilers.txt" || die "could not record the compilers"
"$TOOLCHAIN_BIN/riscv64-unknown-linux-musl-gcc" -v 2>&1 | norm_paths > "$EVIDENCE/toolchain/gcc-v.txt" || die "gcc -v failed"

# Complete or not at all: every binary has all its required prints, the compiler record
# exists, and nothing is empty.
for b in kvm_system libkvm.so libkvm_mmf.so NanoKVM-Server; do
    for kind in dynamic exports imports dynsyms attributes comment size sha256 notes stamps; do
        [ -s "$EVIDENCE/binaries/$b.$kind" ] || die "evidence bundle incomplete: binaries/$b.$kind"
    done
done
for f in compilers.txt gcc-v.txt; do
    [ -s "$EVIDENCE/toolchain/$f" ] || die "evidence bundle incomplete: toolchain/$f"
done
find "$EVIDENCE" -type f -empty | command grep -q . && die "evidence bundle has empty files: $(find "$EVIDENCE" -type f -empty)"
(cd "$EVIDENCE" && find . -type f ! -name SHA256SUMS | LC_ALL=C sort | xargs sha256sum > SHA256SUMS)
[ -s "$EVIDENCE/SHA256SUMS" ] || die "evidence bundle incomplete: SHA256SUMS"
log "evidence bundle ($(find "$EVIDENCE" -type f | wc -l) files):"
(cd "$EVIDENCE" && find . -type f | LC_ALL=C sort | sed 's/^/  /')
log "evidence: build ids and embedded dates:"
for b in kvm_system libkvm.so libkvm_mmf.so NanoKVM-Server; do
    bid="$(awk '/Build ID/ { print $3; exit }' "$EVIDENCE/binaries/$b.notes")"
    nstamps="$(command grep -vc '^(none)$' "$EVIDENCE/binaries/$b.stamps" || true)"
    printf '  %s: build-id %s; date-like strings: %s\n' "$b" "${bid:-none}" "$nstamps"
done

fi # RELEASE: evidence bundle
fi # NATIVE

# --- web (what `make web` runs) ------------------------------------------------
if [ -n "$NEED_WEB" ]; then
log "building the frontend"
(
    cd "$WORK_NANOKVM/web"
    pnpm install --frozen-lockfile
    pnpm build
)
fi


if [ -n "$RELEASE" ]; then
# --- package (what `make package` runs) ----------------------------------------
log "packaging nanokvm_$VERSION"
(
    cd "$WORK_NANOKVM"
    bash scripts/package.sh "$VERSION"
)

OUT="$WORK_NANOKVM/build/release"
TARBALL="$OUT/nanokvm_$VERSION.tar.gz"
for f in "$TARBALL" "$OUT/latest.json" "$TARBALL.sha256"; do
    [ -s "$f" ] || die "package.sh did not produce $f"
done
SHA256="$(tr -d ' \n' < "$TARBALL.sha256")"
printf '%s' "$SHA256" | grep -qE '^[0-9a-f]{64}$' || die "bad sha256 in $TARBALL.sha256: '$SHA256'"
[ "$SHA256" = "$(sha256sum "$TARBALL" | cut -d' ' -f1)" ] || die "sha256 file does not match the tarball"

# The 12 MMF libraries in the package must be the exact bytes build-mmf.sh staged: nothing
# between the build and the archive may swap or rewrite one (fail closed).
log "verifying the MMF libraries inside $(basename "$TARBALL")"
VERIFY_DIR="$HOME/pkg-verify"
rm -rf "$VERIFY_DIR"
mkdir -p "$VERIFY_DIR"
tar -xzf "$TARBALL" -C "$VERIFY_DIR"
for lib in libsys.so libcvi_bin.so libvpu.so libvenc.so libvdec.so libini.so libisp.so \
           libcvi_bin_isp.so libisp_algo.so libae.so libaf.so libawb.so; do
    src="$MMF_OUT/lib/$lib"
    [ "$lib" = libini.so ] && src="$MMF_OUT/lib/3rd/libini.so"
    shipped="$VERIFY_DIR/nanokvm_$VERSION/server/dl_lib/$lib"
    printf '  %s  %s  %s\n' "$(sha256sum "$shipped" | cut -d' ' -f1)" "$(stat -c %s "$shipped")" "$lib"
    cmp -s "$src" "$shipped" || die "$lib in the package is not the pinned build ($src)"
done

# No OpenCV in the package (fail closed): no libopencv* file anywhere in the extracted
# tree, and libkvm.so as packaged has no libopencv NEEDED entry and imports no cv:: symbol.
log "verifying the package carries no OpenCV"
PKG_ROOT="$VERIFY_DIR/nanokvm_$VERSION"
pkg_ocv="$(find "$VERIFY_DIR" -name 'libopencv*')" || die "find failed over $VERIFY_DIR"
[ -z "$pkg_ocv" ] || die "OpenCV libraries in the package: $pkg_ocv"
pkg_kvm="$PKG_ROOT/server/dl_lib/libkvm.so"
[ -f "$pkg_kvm" ] || die "$pkg_kvm is missing from the package"
pkg_dyn="$(readelf -d "$pkg_kvm")" || die "readelf -d failed on the packaged libkvm.so"
pkg_syms="$(readelf --dyn-syms --wide "$pkg_kvm")" || die "readelf --dyn-syms failed on the packaged libkvm.so"
[ "$(printf '%s\n' "$pkg_syms" | awk '$7 == "UND" { n++ } END { print n + 0 }')" -gt 0 ] \
    || die "the packaged libkvm.so has no undefined dynamic symbol: the cv:: check cannot see anything"
pkg_needed="$(printf '%s\n' "$pkg_dyn" | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p' | LC_ALL=C sort -u | tr '\n' ' ')"
pkg_cv="$(printf '%s\n' "$pkg_syms" | awk '$7 == "UND" && $8 ~ /^_ZN2cv|^_ZNK2cv|opencv/ { print $8 }')"
log "packaged libkvm.so: $(stat -c %s "$pkg_kvm") bytes, NEEDED: $pkg_needed"
case " $pkg_needed " in *opencv*) die "the packaged libkvm.so NEEDs OpenCV" ;; esac
[ -z "$pkg_cv" ] || die "the packaged libkvm.so imports cv:: symbols: $pkg_cv"
log "no OpenCV in the package: no libopencv file, no libopencv NEEDED entry, no cv:: import"
rm -rf "$VERIFY_DIR"

fi # RELEASE: package and package checks

if [ -n "$NEED_EMU" ]; then
# --- emulator build of the server (qemu, no cgo, no hardware) -------------------
# Same pinned Go as above. The release server (server/build.sh) is a plain
# `go build`; -trimpath is added so the binary carries no build-host paths.
EMU_SERVER="$WORK_NANOKVM/build/emu/NanoKVM-Server"
log "building the emulator server (-tags nokvm)"
mkdir -p "$(dirname "$EMU_SERVER")"
(
    cd "$WORK_NANOKVM/server"
    CGO_ENABLED=0 GOOS=linux GOARCH=riscv64 go build -trimpath -tags nokvm -o "$EMU_SERVER" .
)
[ -s "$EMU_SERVER" ] || die "the emulator server build produced no $EMU_SERVER"

# gpioedge: the GPIO chardev v2 edge proof for the emulator's gpio-sim kernel
# (tools/gpioedge, no dependencies). Run in the guest; never installed on a device.
EMU_GPIOEDGE="$WORK_NANOKVM/build/emu/gpioedge"
log "building the emulator gpio edge proof (tools/gpioedge)"
(
    cd "$WORK_NANOKVM/tools/gpioedge"
    CGO_ENABLED=0 GOOS=linux GOARCH=riscv64 go build -trimpath -o "$EMU_GPIOEDGE" .
)
[ -s "$EMU_GPIOEDGE" ] || die "the gpioedge build produced no $EMU_GPIOEDGE"

# hdmiint: libkvm's real INT-line code (include/internal/hdmi_int.h) in a tiny
# harness, for the emulator's gpio-sim kernel. Static, guest only.
EMU_HDMIINT="$WORK_NANOKVM/build/emu/hdmiint"
log "building the emulator INT line harness (tools/hdmiint)"
"$HOST_TOOLS_BIN/riscv64-unknown-linux-musl-gcc" -static -O2 -Wall -Wextra \
    -o "$EMU_HDMIINT" "$WORK_NANOKVM/tools/hdmiint/hdmiint.c"
[ -s "$EMU_HDMIINT" ] || die "the hdmiint build produced no $EMU_HDMIINT"
[ -s "$WORK_NANOKVM/scripts/emu-image.sh" ] || die "scripts/emu-image.sh is missing from the tree"
fi # NEED_EMU

# stage_emu <dir>: the emulator files, the same set in a release's emu/ and in target/emu.
stage_emu() {
    local dir="$1"
    install -m 0755 "$EMU_SERVER" "$dir/NanoKVM-Server"
    (cd "$dir" && sha256sum NanoKVM-Server > NanoKVM-Server.sha256)
    install -m 0755 "$EMU_GPIOEDGE" "$dir/gpioedge"
    (cd "$dir" && sha256sum gpioedge > gpioedge.sha256)
    install -m 0755 "$EMU_HDMIINT" "$dir/hdmiint"
    (cd "$dir" && sha256sum hdmiint > hdmiint.sha256)
    install -m 0755 "$WORK_NANOKVM/tools/kvmgpio/kvmgpio" "$dir/kvmgpio"
    (cd "$dir" && sha256sum kvmgpio > kvmgpio.sha256)
    install -m 0755 "$WORK_NANOKVM/scripts/emu-image.sh" "$dir/emu-image.sh"
}

if [ -n "$RELEASE" ]; then
# --- publish to the artifacts share --------------------------------------------
[ -d "$ARTIFACTS" ] && [ -w "$ARTIFACTS" ] || die "$ARTIFACTS is not a writable directory (run this under the build profile)"
DEST="$ARTIFACTS/$VERSION"
if [ -e "$DEST" ]; then
    # A version is published once. The same bytes again is a harmless re-run;
    # anything else would silently replace what devices may already have fetched.
    existing="$(sha256sum "$DEST/nanokvm_$VERSION.tar.gz" 2>/dev/null | cut -d' ' -f1 || true)"
    if [ "$existing" = "$SHA256" ]; then
        log "$DEST already holds this exact package (sha256 $SHA256); leaving it"
    else
        die "$DEST already exists with different content (existing sha256 '${existing:-none}', this build $SHA256); bump the version"
    fi
else
    STAGE="$ARTIFACTS/.nanokvm-$VERSION.$$"
    rm -rf "$STAGE"
    mkdir "$STAGE"
    cp "$TARBALL" "$OUT/latest.json" "$TARBALL.sha256" "$STAGE/"
    # emu/ is for the qemu emulator only: NOT in the OTA tarball, NOT signed,
    # and must never be copied to the update base.
    mkdir "$STAGE/emu"
    stage_emu "$STAGE/emu"
    # evidence/ is build evidence only: NOT in the OTA tarball, NOT signed.
    cp -a "$EVIDENCE" "$STAGE/evidence"
    mv "$STAGE" "$DEST"
    log "published $DEST"
    [ -s "$DEST/evidence/SHA256SUMS" ] || die "$DEST/evidence was not published"
    (cd "$DEST/evidence" && sha256sum -c --quiet SHA256SUMS) || die "$DEST/evidence differs from what was built"
    log "published evidence bundle $DEST/evidence ($(find "$DEST/evidence" -type f | wc -l) files)"
fi

echo
cat "$OUT/latest.json"
echo
echo "version:   $VERSION"
echo "artifacts: $DEST/{nanokvm_$VERSION.tar.gz,latest.json,nanokvm_$VERSION.tar.gz.sha256}"
echo "emulator:  $DEST/emu/{NanoKVM-Server,NanoKVM-Server.sha256,emu-image.sh} (not signed, not for the update base)"
echo "evidence:  $DEST/evidence/ (binary fingerprints, compile flags, compilers used; not in the package)"
echo "sha256:    $SHA256"
echo "sign name: nanokvm-$VERSION-riscv64"
echo "next:      keymaster_sign_digest kind=app name=nanokvm-$VERSION-riscv64 sha256=$SHA256"
echo "           -> write the envelope to $DEST/nanokvm_$VERSION.tar.gz.sig"
echo "then:      cd /data/nfs/artifacts/nanokvm/$VERSION && artefacts place -project nanokvm -replace latest.json nanokvm_$VERSION.tar.gz nanokvm_$VERSION.tar.gz.sig latest.json"
echo "           (unity artefacts >=2.2; the update base keeps every release, so never publish/cp over it — scripts/README.md)"
fi # RELEASE: publish

# --- publish the partial targets -----------------------------------------------
# Never into a release directory: /artifacts/partial/<commit>/<target>/, each with a
# SHA256SUMS, staged beside it and renamed. Different bytes already there are a failure.
publish_partial() {
    local t="$1" dest stage b
    dest="$ARTIFACTS/partial/$FORGE_COMMIT/$t"
    stage="$ARTIFACTS/partial/$FORGE_COMMIT/.stage-$t.$$"
    rm -rf "$stage"
    mkdir -p "$stage"
    case "$t" in
        server)
            require_riscv64 "$WORK_NANOKVM/server/NanoKVM-Server"
            install -m 0755 "$WORK_NANOKVM/server/NanoKVM-Server" "$stage/NanoKVM-Server"
            ;;
        kvm-system)
            require_riscv64 "$WORK_NANOKVM/kvmapp/kvm_system/kvm_system"
            install -m 0755 "$WORK_NANOKVM/kvmapp/kvm_system/kvm_system" "$stage/kvm_system"
            ;;
        libs)
            mkdir "$stage/dl_lib"
            for b in libkvm.so libkvm_mmf.so libsys.so libcvi_bin.so libvpu.so libvenc.so libvdec.so libini.so \
                     libisp.so libcvi_bin_isp.so libisp_algo.so libae.so libaf.so libawb.so; do
                require_riscv64 "$WORK_NANOKVM/kvmapp/server/dl_lib/$b"
                install -m 0755 "$WORK_NANOKVM/kvmapp/server/dl_lib/$b" "$stage/dl_lib/$b"
            done
            ;;
        web)
            [ -s "$WORK_NANOKVM/web/dist/index.html" ] || die "the frontend build produced no web/dist/index.html"
            cp -a "$WORK_NANOKVM/web/dist" "$stage/dist"
            ;;
        emu)
            stage_emu "$stage"
            ;;
        *) die "publish_partial: unknown target '$t'" ;;
    esac
    (cd "$stage" && find . -type f | LC_ALL=C sort | xargs -d '\n' sha256sum) > "$stage.sums" \
        || die "could not checksum target/$t"
    [ -s "$stage.sums" ] || die "target/$t produced nothing"
    mv "$stage.sums" "$stage/SHA256SUMS"
    if [ -e "$dest" ]; then
        if diff -r "$stage" "$dest" >/dev/null; then
            log "$dest already holds these exact bytes; leaving it"
            rm -rf "$stage"
        else
            rm -rf "$stage"
            die "$dest already exists with different content; it is not overwritten"
        fi
    else
        mv -T "$stage" "$dest" || die "could not publish $dest"
        log "published $dest"
    fi
    (cd "$dest" && sha256sum -c --quiet SHA256SUMS) || die "$dest differs from its SHA256SUMS"
    sed 's/^/  /' "$dest/SHA256SUMS"
}

if [ -n "$PARTIALS" ]; then
    [ -d "$ARTIFACTS" ] && [ -w "$ARTIFACTS" ] || die "$ARTIFACTS is not a writable directory (run this under the build profile)"
    for t in $PARTIALS; do
        publish_partial "$t"
    done
fi
