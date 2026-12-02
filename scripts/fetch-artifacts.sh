#!/usr/bin/env bash
# Download and verify build artifacts from AIShie upstream GitHub Releases for
# assembling the single-tenant aishie-tenant container image.
#
# Usage:
#   scripts/fetch-artifacts.sh \
#     [--core TAG] [--runtime TAG] [--frontend TAG] \
#     [--arch amd64,arm64] [--out artifacts] [--repo-owner AIShie-Education]
set -euo pipefail

core_tag="edge"
runtime_tag="edge"
frontend_tag="edge"
arch_list="amd64,arm64"
out_dir="artifacts"
repo_owner="AIShie-Education"

usage() {
  cat >&2 <<'EOF'
usage: fetch-artifacts.sh [--core TAG] [--runtime TAG] [--frontend TAG] [--arch amd64,arm64] [--out DIR] [--repo-owner OWNER]
EOF
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --core) [ $# -ge 2 ] || usage; core_tag=$2; shift 2 ;;
    --core=*) core_tag=${1#*=}; shift ;;
    --runtime) [ $# -ge 2 ] || usage; runtime_tag=$2; shift 2 ;;
    --runtime=*) runtime_tag=${1#*=}; shift ;;
    --frontend) [ $# -ge 2 ] || usage; frontend_tag=$2; shift 2 ;;
    --frontend=*) frontend_tag=${1#*=}; shift ;;
    --arch) [ $# -ge 2 ] || usage; arch_list=$2; shift 2 ;;
    --arch=*) arch_list=${1#*=}; shift ;;
    --out) [ $# -ge 2 ] || usage; out_dir=$2; shift 2 ;;
    --out=*) out_dir=${1#*=}; shift ;;
    --repo-owner) [ $# -ge 2 ] || usage; repo_owner=$2; shift 2 ;;
    --repo-owner=*) repo_owner=${1#*=}; shift ;;
    -h | --help) usage ;;
    *) echo "fetch-artifacts.sh: unknown option: $1" >&2; usage ;;
  esac
done

command -v gh >/dev/null 2>&1 || { echo "fetch-artifacts.sh: gh CLI is required" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "fetch-artifacts.sh: jq is required" >&2; exit 1; }
command -v tar >/dev/null 2>&1 || { echo "fetch-artifacts.sh: tar is required" >&2; exit 1; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    echo "fetch-artifacts.sh: sha256sum or shasum is required" >&2
    exit 1
  fi
}

verify_checksum() {
  local sumfile=$1 dir=$2 file=$3
  local expected actual
  expected=$(awk -v f="$file" '
    {
      name = $2
      sub(/^\.\//, "", name)
      sub(/^\*/, "", name)
      if (name == f) { print $1; exit }
    }' "$sumfile")
  if [ -z "$expected" ]; then
    echo "fetch-artifacts.sh: $file is missing from $sumfile" >&2
    exit 1
  fi
  actual=$(sha256_file "$dir/$file")
  if [ "$expected" != "$actual" ]; then
    echo "fetch-artifacts.sh: SHA-256 mismatch for $dir/$file (expected $expected, got $actual)" >&2
    exit 1
  fi
  printf '%s' "$actual"
}

IFS=',' read -r -a arches <<< "$arch_list"
[ "${#arches[@]}" -gt 0 ] || { echo "fetch-artifacts.sh: at least one architecture is required" >&2; exit 1; }
for arch in "${arches[@]}"; do
  case "$arch" in
    amd64 | arm64) ;;
    *) echo "fetch-artifacts.sh: unsupported architecture: $arch (expected amd64 or arm64)" >&2; exit 1 ;;
  esac
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/core" "$work/runtime" "$work/frontend"

echo "== Downloading AIShie-Core ($core_tag) for ${arch_list}"
core_patterns=(-p "aishie-core.sha256")
for arch in "${arches[@]}"; do
  core_patterns+=(-p "aishie-core-linux-$arch")
done
gh release download "$core_tag" -R "$repo_owner/AIShie-Core" -D "$work/core" "${core_patterns[@]}"

echo "== Downloading AIShie-Agent-Runtime ($runtime_tag) for ${arch_list}"
runtime_patterns=(-p "aishie-agent-runtime.sha256" -p "aishie-agent-runtime-runner.tar.gz")
for arch in "${arches[@]}"; do
  runtime_patterns+=(-p "aishie-agent-runtime-linux-$arch")
done
gh release download "$runtime_tag" -R "$repo_owner/AIShie-Agent-Runtime" -D "$work/runtime" "${runtime_patterns[@]}"

echo "== Downloading AIShie-Frontend ($frontend_tag)"
gh release download "$frontend_tag" -R "$repo_owner/AIShie-Frontend" -D "$work/frontend" \
  -p "frontend-dist.tar.gz" -p "frontend-dist.tar.gz.sha256"

echo "== Verifying SHA-256 checksums and staging into $out_dir"
stage="$work/stage"
mkdir -p "$stage"

for arch in "${arches[@]}"; do
  mkdir -p "$stage/linux/$arch"
  verify_checksum "$work/core/aishie-core.sha256" "$work/core" "aishie-core-linux-$arch" >/dev/null
  cp "$work/core/aishie-core-linux-$arch" "$stage/linux/$arch/aishie-core"
  chmod 0755 "$stage/linux/$arch/aishie-core"

  verify_checksum "$work/runtime/aishie-agent-runtime.sha256" "$work/runtime" "aishie-agent-runtime-linux-$arch" >/dev/null
  cp "$work/runtime/aishie-agent-runtime-linux-$arch" "$stage/linux/$arch/aishie-agent-runtime"
  chmod 0755 "$stage/linux/$arch/aishie-agent-runtime"
done

runner_sha=$(verify_checksum "$work/runtime/aishie-agent-runtime.sha256" "$work/runtime" "aishie-agent-runtime-runner.tar.gz")
frontend_sha=$(verify_checksum "$work/frontend/frontend-dist.tar.gz.sha256" "$work/frontend" "frontend-dist.tar.gz")

tar -tzf "$work/runtime/aishie-agent-runtime-runner.tar.gz" > "$work/runner.files"
grep -Eq '^(\./)?dist/index\.js$' "$work/runner.files" || {
  echo "fetch-artifacts.sh: aishie-agent-runtime-runner.tar.gz lacks dist/index.js" >&2
  exit 1
}
grep -Eq '^(\./)?package\.json$' "$work/runner.files" || {
  echo "fetch-artifacts.sh: aishie-agent-runtime-runner.tar.gz lacks package.json" >&2
  exit 1
}

tar -tzf "$work/frontend/frontend-dist.tar.gz" > "$work/frontend.files"
for req in index.html version.json; do
  grep -Eq "^(\./)?${req}\$" "$work/frontend.files" || {
    echo "fetch-artifacts.sh: frontend-dist.tar.gz lacks $req" >&2
    exit 1
  }
done
grep -Eq '^(\./)?assets/' "$work/frontend.files" || {
  echo "fetch-artifacts.sh: frontend-dist.tar.gz lacks assets/" >&2
  exit 1
}

cp "$work/runtime/aishie-agent-runtime-runner.tar.gz" "$stage/aishie-agent-runtime-runner.tar.gz"
cp "$work/frontend/frontend-dist.tar.gz" "$stage/frontend-dist.tar.gz"

core_amd64_sha=""
runtime_amd64_sha=""
core_arm64_sha=""
runtime_arm64_sha=""
[ ! -f "$stage/linux/amd64/aishie-core" ] || core_amd64_sha=$(sha256_file "$stage/linux/amd64/aishie-core")
[ ! -f "$stage/linux/amd64/aishie-agent-runtime" ] || runtime_amd64_sha=$(sha256_file "$stage/linux/amd64/aishie-agent-runtime")
[ ! -f "$stage/linux/arm64/aishie-core" ] || core_arm64_sha=$(sha256_file "$stage/linux/arm64/aishie-core")
[ ! -f "$stage/linux/arm64/aishie-agent-runtime" ] || runtime_arm64_sha=$(sha256_file "$stage/linux/arm64/aishie-agent-runtime")

jq -n \
  --arg core_tag "$core_tag" \
  --arg runtime_tag "$runtime_tag" \
  --arg frontend_tag "$frontend_tag" \
  --arg core_amd64 "$core_amd64_sha" \
  --arg core_arm64 "$core_arm64_sha" \
  --arg runtime_amd64 "$runtime_amd64_sha" \
  --arg runtime_arm64 "$runtime_arm64_sha" \
  --arg runner_sha "$runner_sha" \
  --arg frontend_sha "$frontend_sha" \
  '{
    core: { tag: $core_tag, sha256: { amd64: $core_amd64, arm64: $core_arm64 } },
    runtime: { tag: $runtime_tag, sha256: { amd64: $runtime_amd64, arm64: $runtime_arm64 }, runner_sha256: $runner_sha },
    frontend: { tag: $frontend_tag, sha256: $frontend_sha }
  }' > "$stage/manifest.json"

rm -rf "$out_dir"
mkdir -p "$(dirname "$out_dir")"
mv "$stage" "$out_dir"
echo "== Staged artifacts in $out_dir"
cat "$out_dir/manifest.json"
