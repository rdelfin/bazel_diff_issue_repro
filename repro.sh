#!/usr/bin/env bash
# Shows that `generate-hashes --partialGraph` misses a target that depends on a changed
# toolchain only through toolchain resolution, while the default mode selects it.
#
# Usage: ./repro.sh [BASE_REF] [CHANGED_REF]
#   BAZEL_DIFF          path to a bazel-diff binary (default: download BAZEL_DIFF_VERSION)
#   BAZEL_DIFF_VERSION  release to download (default: 83.0.0)
#   BAZEL               Bazel launcher (default: bazelisk, else bazel)
set -euo pipefail

readonly BASE_REF="${1:-main}"
readonly CHANGED_REF="${2:-bump-tool-version}"
readonly READER="//app:bin"
readonly FINE_GRAINED_REPOS="@tool_data"
readonly BAZEL_DIFF_VERSION="${BAZEL_DIFF_VERSION:-83.0.0}"
# Known sha256 sums of bazel-diff-rust-linux-amd64 releases.
declare -A KNOWN_SHA256=(
  [82.0.0]=d8bdb2c0c48917c194254783a19d28d21bcef4e92dffacf9ba02053cc6c76fc1
  [83.0.0]=271a9180644eb1a400faa5032426f8ad01e375874d10df8aa08660f911585314
)

workspace=$(cd "$(dirname "$0")" && pwd)
state_dir="${workspace}/.repro"
out_dir="${state_dir}/out"
mkdir -p "$state_dir" "$out_dir"

bazel="${BAZEL:-$(command -v bazelisk || command -v bazel)}"

fetch_bazel_diff() {
  local asset
  case "$(uname -s):$(uname -m)" in
  Linux:x86_64) asset="bazel-diff-rust-linux-amd64" ;;
  Linux:aarch64 | Linux:arm64) asset="bazel-diff-rust-linux-arm64" ;;
  Darwin:arm64) asset="bazel-diff-rust-macos-arm64" ;;
  *)
    echo "No bazel-diff release binary for this platform; set BAZEL_DIFF" >&2
    exit 1
    ;;
  esac
  local binary="${state_dir}/bin/${BAZEL_DIFF_VERSION}/${asset}"
  if [[ ! -x "$binary" ]]; then
    mkdir -p "$(dirname "$binary")"
    curl -fsSL -o "$binary" \
      "https://github.com/Tinder/bazel-diff/releases/download/v${BAZEL_DIFF_VERSION}/${asset}"
    chmod +x "$binary"
  fi
  local expected="${KNOWN_SHA256[$BAZEL_DIFF_VERSION]:-}"
  if [[ "$asset" == bazel-diff-rust-linux-amd64 && -n "$expected" ]]; then
    echo "${expected}  ${binary}" | sha256sum --check --status || {
      echo "sha256 mismatch for ${binary}" >&2
      exit 1
    }
  fi
  echo "$binary"
}

bazel_diff="${BAZEL_DIFF:-$(fetch_bazel_diff)}"

# --partialGraph hashes the working tree as it is, including untracked files, so each
# revision must be a clean checkout of its commit.
if [[ -n "$(git -C "$workspace" status --porcelain)" ]]; then
  echo "The checkout has local changes; commit or stash them first" >&2
  exit 1
fi
original_ref=$(git -C "$workspace" symbolic-ref --quiet --short HEAD || git -C "$workspace" rev-parse HEAD)
trap 'git -C "$workspace" checkout --quiet "$original_ref"' EXIT

# hash_revision REF MODE: writes ${out_dir}/REF.MODE.json.
hash_revision() {
  local ref=$1 mode=$2
  local -a mode_args=()
  [[ "$mode" == partial ]] && mode_args=(--partialGraph)
  git -C "$workspace" checkout --quiet "$ref"
  "$bazel_diff" generate-hashes -w "$workspace" -b "$bazel" \
    --fineGrainedHashExternalRepos="$FINE_GRAINED_REPOS" "${mode_args[@]}" \
    "${out_dir}/${ref//\//_}.${mode}.json" >"${out_dir}/${ref//\//_}.${mode}.log" 2>&1
}

built_output() {
  git -C "$workspace" checkout --quiet "$1"
  (cd "$workspace" && "$bazel" build --ui_event_filters=-info,-stdout,-stderr --noshow_progress "$READER" &&
    cat bazel-bin/app/bin.txt)
}

impacted() {
  local mode=$1
  "$bazel_diff" get-impacted-targets -w "$workspace" -b "$bazel" \
    --startingHashes "${out_dir}/${BASE_REF//\//_}.${mode}.json" \
    --finalHashes "${out_dir}/${CHANGED_REF//\//_}.${mode}.json" \
    -o "${out_dir}/impacted.${mode}.txt" >"${out_dir}/impacted.${mode}.log" 2>&1
  sort "${out_dir}/impacted.${mode}.txt"
}

echo "bazel-diff: $("$bazel_diff" --version 2>&1 | head -1) ($bazel_diff)"
echo "bazel:      $("$bazel" --version 2>/dev/null | head -1)"
echo
echo "== What ${READER} builds"
echo "${BASE_REF}: $(built_output "$BASE_REF")"
echo "${CHANGED_REF}: $(built_output "$CHANGED_REF")"

for ref in "$BASE_REF" "$CHANGED_REF"; do
  for mode in default partial; do
    hash_revision "$ref" "$mode"
  done
done

declare -A selected
for mode in default partial; do
  echo
  echo "== Impacted targets, ${mode} mode$([[ $mode == partial ]] && echo " (--partialGraph, full generation)")"
  targets=$(impacted "$mode")
  while read -r target; do echo "  $target"; done <<<"$targets"
  if grep -Fxq "$READER" <<<"$targets"; then selected[$mode]=yes; else selected[$mode]=no; fi
done

echo
echo "== Result"
echo "${READER} selected: default mode=${selected[default]}, --partialGraph=${selected[partial]}"
if [[ "${selected[default]}" != "${selected[partial]}" ]]; then
  echo "The two modes select different targets, and the output of ${READER} changed."
  exit 1
fi
echo "Both modes select the same targets."
