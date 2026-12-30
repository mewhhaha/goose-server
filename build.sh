#!/usr/bin/env bash
# Build an entrypoint and its sibling modules without changing its source tree.
set -euo pipefail

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'USAGE'
Usage: ./build.sh [entrypoint.goose ...]
With no entrypoints, build the arena and client examples.
BUILD_DIR chooses the output directory (default: build/ beside this script).
Set BACKEND=x64 or aarch64 and OPT=-O0, -O1 or -O2 (default: x64, -O2).
Use GOOSEW and WTIME_AOT_BIN to supply local tools. See docs/operations.md.
USAGE
    exit 0
fi

root=$(cd "$(dirname "$0")" && pwd)
out=${BUILD_DIR:-"$root/build"}
mkdir -p "$out"
out=$(realpath "$out")
work=$(mktemp -d "$out/.stage.XXXXXX")
trap 'rm -rf "$work"' EXIT

goose_version=v2026.6-35
wtime_version=v0.18.59
goose_digest=3031d5fd6b13976c18bf4c27ea1fca973a9f5c173fd15617305a548939081695
wtime_digest=c3d6761af1bf893e35b3472561c90de052fa955bb7d544d31615cef5c7e2bdec

fetch() {
    local repo=$1 version=$2 name=$3 digest=$4 dest=$5
    local url="https://github.com/mewhhaha/$repo/releases/download/$version/$name.tar.gz"
    echo "Fetching $repo $version" >&2
    curl -fsSL --retry 4 --retry-max-time 180 -o "$work/archive.tar.gz" "$url"
    (cd "$work" && echo "$digest  archive.tar.gz" | sha256sum --check --status) || {
        echo "Checksum mismatch for $name" >&2
        exit 1
    }
    mkdir -p "$work/$name" "$out/tools"
    if [[ $repo == goose-to-wasm ]]; then
        tar -xzf "$work/archive.tar.gz" -C "$work/$name" --strip-components=1
    else
        tar -xzf "$work/archive.tar.gz" -C "$work/$name" wtime-aot LICENSE-APACHE LICENSE-MIT
    fi
    # Another concurrent build may just have installed the same release.
    mv -T "$work/$name" "$dest" 2>/dev/null || [[ -d $dest ]]
}

if [[ $(uname -sm) != "Linux x86_64" && ( -z ${GOOSEW:-} || -z ${WTIME_AOT_BIN:-} ) ]]; then
    echo "The pinned build tools run on Linux x86-64. Set GOOSEW and WTIME_AOT_BIN for another host." >&2
    exit 2
fi
goosedir="$out/tools/goose-$goose_version"
wtimedir="$out/tools/wtime-$wtime_version"
if [[ -z ${GOOSEW:-} ]]; then
    GOOSEW="$goosedir/bin/goosew"
    if [[ ! -x $GOOSEW ]]; then
        fetch goose-to-wasm "$goose_version" "goose-to-wasm-$goose_version-linux-x64" "$goose_digest" "$goosedir"
    fi
fi
if [[ -z ${WTIME_AOT_BIN:-} ]]; then
    WTIME_AOT_BIN="$wtimedir/wtime-aot"
    if [[ ! -x $WTIME_AOT_BIN ]]; then
        fetch wtime "$wtime_version" "wtime-aot-$wtime_version-x86_64-unknown-linux-gnu" "$wtime_digest" "$wtimedir"
    fi
fi
compiler=$(realpath "$(command -v "$GOOSEW")")
host=${GOOSE_HOST:-"$(dirname "$compiler")/../host/linux"}
host=$(realpath "$host")
backend=${BACKEND:-x64}
cpu=()
case $backend in
    x64) arch=x64; sigmask=14; signalfd=289; sendmmsg=307; cpu=(--target-cpu x86-64-v2) ;;
    aarch64) arch=arm64; sigmask=135; signalfd=74; sendmmsg=269 ;;
    *) echo "Use BACKEND=x64 or BACKEND=aarch64" >&2; exit 2 ;;
esac
opt=${OPT:--O2}
flags=()
case $opt in
    -O0) flags=(--debug) ;;
    -O1|-O2) ;;
    *) echo "Use OPT=-O0, -O1 or -O2" >&2; exit 2 ;;
esac

# Build the bundled Linux host with signalfd and UDP sendmmsg extensions.
mkdir "$work/host"
ln -s "$host/calls.goose" "$host/$arch" "$work/host/"
cp "$root/host/stop.goose" "$work/host/"
cat > "$work/host/platform.goose" <<PLATFORM
import $arch.numbers;
let SIGPROCMASK: i64 = $sigmask;
let SIGNALFD4: i64 = $signalfd;
let SENDMMSG: i64 = $sendmmsg;
PLATFORM
"$compiler" "$work/host/stop.goose" --library --target wasm-direct --wasm-memory64 \
    --wasm-fixed-regions --wasm-max-pages 32 --wasm-outline -O2 -o "$work/host.wasm"

if [[ $# == 0 ]]; then set -- "$root/examples/arena.goose" "$root/examples/client.goose"; fi
for entry in "$@"; do
    src=$(realpath "$entry")
    dir=$(dirname "$src")
    name=$(basename "$src" .goose)
    if [[ ! -f $src || $src != *.goose ]]; then echo "Expected a .goose entrypoint" >&2; exit 2; fi
    # goosew resolves imports next to the entrypoint. Stage links to library
    # modules, then the application's modules and embed_file assets.
    stage=$(mktemp -d "$work/app.XXXXXX")
    ln -s "$host/linux.goose" "$root"/src/*.goose "$root/src/server" "$stage/"
    for path in "$dir"/*; do
        [[ -f $path || -d $path ]] || continue
        base=$(basename "$path")
        if [[ ! -e $stage/$base && $path != "$out" ]]; then ln -s "$path" "$stage/$base"; fi
    done
    module="$stage/$name.goose"
    if [[ ! "$module" -ef "$src" ]]; then
        # A game entrypoint named server.goose may itself import server.
        # Keep the library's module name and compile a private source copy.
        module=$(mktemp --suffix=.goose "$stage/entry_XXXXXX")
        cp "$src" "$module"
    fi
    "$compiler" "$module" --target wasm-direct --wasm-memory64 --wasm-bundled-host \
        --wasm-sparse-stacks --wasm-max-pages 65536 "$opt" "${flags[@]}" -o "$work/app.wasm"
    "$WTIME_AOT_BIN" "$work/app.wasm" --backend "$backend" "${cpu[@]}" \
        --guard-pages --host "$work/host.wasm" -o "$work/app"
    mv -T "$work/app.wasm" "$out/$name.wasm"
    mv -T "$work/app" "$out/$name"
    echo "Built $out/$name"
done
mv -T "$work/host.wasm" "$out/host-$backend.wasm"
