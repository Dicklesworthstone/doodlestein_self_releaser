#!/usr/bin/env bash
# Exercise the public generator and generated client using a genuine static Go
# executable that runs on both Linux libc variants. No network is required.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd -P)
case "$(uname -s)/$(uname -m)" in
    Linux/x86_64) platform=linux/amd64; cpu=x86_64 ;;
    Linux/aarch64) platform=linux/arm64; cpu=aarch64 ;;
    *) echo 'SKIP: Linux amd64 or arm64 required'; exit 0 ;;
esac
for tool in git jq yq go tar gzip sha256sum; do
    command -v "$tool" >/dev/null || { echo "SKIP: $tool required"; exit 0; }
done
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export DSR_CONFIG_DIR="$work/config" DSR_STATE_DIR="$work/state" DSR_CACHE_DIR="$work/dsr-cache"
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1 GOTOOLCHAIN=local
export DSR_GH_TOKEN='' GH_TOKEN='' GITHUB_TOKEN=''
gnu="$cpu-unknown-linux-gnu"
musl="$cpu-unknown-linux-musl"
cfg="$DSR_CONFIG_DIR/repos.d/app.yaml"
mkdir -p "$DSR_CONFIG_DIR/repos.d" "$work/source/cmd/gnu-helper" "$work/source/cmd/worker"
cat > "$work/source/main.go" <<'GO'
package main
import ("fmt"; "os"; "path/filepath")
func main() { fmt.Println(filepath.Base(os.Args[0]) + " 1.2.3") }
GO
for command in worker gnu-helper; do cp "$work/source/main.go" "$work/source/cmd/$command/main.go"; done
printf 'module example.org/app\n\ngo 1.20\n' > "$work/source/go.mod"
(cd "$work/source" && CGO_ENABLED=0 go build -o "$work/static" .)
git -C "$work/source" init -q
git -C "$work/source" add .
git -C "$work/source" -c user.name=Fixture -c user.email=fixture@example.org commit -qm 'Pinned commands'
git config --global url."file://$work/source".insteadOf https://github.com/example/app.git
pin=$(git -C "$work/source" rev-parse HEAD)
jq -n --arg platform "$platform" --arg gnu "$gnu" --arg musl "$musl" '{
  tool_name:"app", repo:"example/app", binary_name:"app", language:"go", targets:[$platform],
  target_triples:{($platform):[$gnu,$musl]}, archive_format:"tar.gz", linux_libc_fallback:"musl",
  artifact_naming:"${name}-${version}-${target_triple}.${ext}",
  workspace_binaries:["app","global-helper"],
  workspace_binaries_by_target:{($platform):["app","worker"],($platform+"@"+$gnu):["app","worker","gnu-helper"]}
}' > "$cfg"
"$ROOT/dsr" --json installer generate app --output-dir "$work/generated" > "$work/generated.json"
client="$work/generated/app/install.sh"
bash -n "$client"
mkdir "$work/bin"
# The host adapter makes automatic selection deterministic on both Linux libcs.
printf '#!/bin/sh\nprintf "ldd (GNU libc) 2.34\\n"\n' > "$work/bin/ldd"
chmod +x "$work/bin/ldd"
export PATH="$work/bin:$PATH"
archive() {
    local triple=$1 label=$2
    shift 2
    local file="$work/$label.tar.gz" name
    mkdir "$work/$label"
    for name in "$@"; do cp "$work/static" "$work/$label/$name"; done
    tar -czf "$file" -C "$work/$label" "$@"
    printf '%s  app-1.2.3-%s.tar.gz\n' "$(sha256sum < "$file" | cut -d' ' -f1)" "$triple" > "$file.sha256"
}
install_case() {
    local label=$1; shift
    bash "$client" --version v1.2.3 --dir "$work/prefix-$label" --cache-dir "$work/cache" \
        --non-interactive --json --no-skills "$@" > "$work/$label.json"
}
family() {
    local label=$1; shift
    local name
    jq -e --args '.status=="success" and [.binaries[].name]==$ARGS.positional' \
        "$@" < "$work/$label.json" > /dev/null
    for name in "$@"; do
        [[ "$("$work/prefix-$label/$name" --version)" == "$name 1.2.3" ]]
    done
    [[ ! -e "$work/prefix-$label/global-helper" ]]
}
archive "$gnu" gnu-archive app worker gnu-helper
archive "$musl" musl-archive app worker
install_case detected --offline "$work/gnu-archive.tar.gz"
family detected app worker gnu-helper
install_case explicit --libc musl --offline "$work/musl-archive.tar.gz"
family explicit app worker
[[ ! -e "$work/prefix-explicit/gnu-helper" ]]
printf 'owned by user\n' > "$work/prefix-detected/notes"
install_case detected --yes --libc musl --offline "$work/musl-archive.tar.gz"
family detected app worker
cmp "$work/static" "$work/prefix-detected/gnu-helper"
[[ "$(cat "$work/prefix-detected/notes")" == 'owned by user' ]]

# A GNU cache miss can select musl. The already-verified GNU family must not
# be required for the secondary archive, and an explicit GNU request is exact.
asset="app-1.2.3-$musl.tar.gz"
cache="$work/cache/app/example/app/v1.2.3/${platform//\//-}-$musl/tar.gz/$asset"
mkdir -p "$cache"
cp "$work/musl-archive.tar.gz" "$cache/payload"
cp "$work/musl-archive.tar.gz.sha256" "$cache/payload.sha256"
install_case fallback --offline
family fallback app worker
[[ ! -e "$work/prefix-fallback/gnu-helper" ]]
if install_case exact-miss --offline --libc gnu; then exit 1; fi
[[ ! -e "$work/prefix-exact-miss/app" ]]
archive "$gnu" incomplete app worker
if install_case incomplete --offline "$work/incomplete.tar.gz"; then exit 1; fi
[[ ! -e "$work/prefix-incomplete/app" ]]
# Stop the isolated installation writer at an actual rename with its complete
# GNU journal already on disk. Recovery must recognize that exact family.
export VARIANT_TEST_PREFIX="$work/prefix-crash" VARIANT_REAL_MV
VARIANT_REAL_MV=$(command -v mv)
cat > "$work/bin/mv" <<'MV'
#!/usr/bin/env bash
set -eu
"$VARIANT_REAL_MV" "$@"
if [[ "${@: -2:1}" == */new/app && "${@: -1}" == "$VARIANT_TEST_PREFIX/app" ]]; then
    group=$(jq -er '.process_group' "$VARIANT_TEST_PREFIX/.dsr-install.lock/journal.json")
    [[ "$(ps -o pgid= -p "$BASHPID" | tr -d ' ')" == "$group" ]]
    kill -KILL -- "-$group"
fi
MV
chmod +x "$work/bin/mv"
mkdir -p "$VARIANT_TEST_PREFIX"
printf 'previous bytes\n' > "$VARIANT_TEST_PREFIX/app"
if install_case crash --yes --libc gnu --offline "$work/gnu-archive.tar.gz"; then exit 1; fi
cmp "$work/static" "$VARIANT_TEST_PREFIX/app"
rm "$work/bin/mv"
bash "$client" --dir "$VARIANT_TEST_PREFIX" --recover --yes --json > "$work/recovered.json"
[[ "$(cat "$VARIANT_TEST_PREFIX/app")" == 'previous bytes' && ! -e "$VARIANT_TEST_PREFIX/gnu-helper" ]]
jq -e '.recovery.outcome=="rolled-back"' "$work/recovered.json" >/dev/null
bash "$client" --dir "$work/prefix-source" --non-interactive --json --no-skills \
    --from-source --source-ref "$pin" > "$work/source.json"
family source app worker gnu-helper
jq -e '.method=="source"' "$work/source.json" >/dev/null

jq --arg p "$platform" '.workspace_binaries_by_target[$p+"@undeclared-triple"]=["app"]' \
    "$cfg" > "$work/invalid.json"
cp "$work/invalid.json" "$cfg"
if "$ROOT/dsr" --json installer generate app --output-dir "$work/invalid" > /dev/null; then exit 1; fi
printf '%s\n' 'PASS: native GNU, explicit musl, musl cache fallback, exact cache miss, incomplete GNU, recovery, native source and undeclared variant'
