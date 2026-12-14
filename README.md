# bazel-diff: `--partialGraph` and toolchain readers

A minimal reproduction for [bazel-diff](https://github.com/Tinder/bazel-diff).

Seen with bazel-diff 82.0.0 and 83.0.0, and Bazel 9.3.3.

## What fails

A target gets its data through a toolchain. The toolchain's data changes. The default mode reports the
target as impacted, but `--partialGraph` does not, also in a full generation (no `--baseHashes`).

### The workspace in one picture

```
MODULE.bazel
  tool_data.version(version = "1")        <- the only line the branch changes
  register_toolchains("//toolchain:demo_toolchain")
        |
        | the module extension generates a repository
        v
@tool_data//:version.txt  = "tool version 1"
        |
        | "data" attribute
        v
//toolchain:demo_toolchain_impl            (the toolchain)
        |
        | registered for //toolchain:toolchain_type
        v
//app:bin                                  (the reader)
  reader rule, toolchains = [toolchain_type]
  copies the toolchain's data into bin.txt
```

`//app:bin` has no attribute that names the toolchain. It only asks for a toolchain of a type, and Bazel
finds the toolchain at analysis time, through toolchain resolution.

### What the branch changes

```
main:               version = "1"  ->  bin.txt = "tool version 1"
bump-tool-version:  version = "2"  ->  bin.txt = "tool version 2"
```

The output of `//app:bin` changes, so we expect bazel-diff to report `//app:bin` as impacted.

### What each mode sees

bazel-diff builds a graph of which target depends on which. A change moves up the arrows, from the
changed target to every target that depends on it.

Default mode: bazel-diff adds a link from each reader to the toolchains it can resolve.

```
@tool_data//:version.txt   CHANGED
        ^
        |
demo_toolchain_impl        CHANGED
        ^
        |  toolchain link (added by bazel-diff)
        |
//app:bin                  CHANGED   <- impacted
```

`--partialGraph`: we don't see the toolchain link.

```
@tool_data//:version.txt   CHANGED
        ^
        |
demo_toolchain_impl        CHANGED

        (no link)

//app:bin                  unchanged <- not impacted
```

Both modes find the same changed targets at the bottom. Only the default mode carries the change up to
`//app:bin`.

### Why the link may be missing

Plain `bazel query` doesn't show the link, because `//app:bin` names only a toolchain *type*. bazel-diff
adds these links in an extra step, and that step runs only under some conditions (see
[Possible cause](#possible-cause)):

```
add toolchain links?
  needs: fine-grained external repos      yes (@tool_data)
  needs: physical_sources                 default mode: yes
                                          --partialGraph: no  <- step skipped
```

Without fine-grained repositories, the step is skipped in both modes. Then neither mode reports
`//app:bin`, and the modes agree. That is why this reproduction passes
`--fineGrainedHashExternalRepos=@tool_data`, and why the toolchain's data comes from that repository.

### What we expected

We expected the two modes to select the same targets, because bazel-diff's README says that a fallback "costs
speed, never correctness", and that the nightly `partial-graph-bench` checks "exact agreement with the
default mode". It is possible that this case is outside what `--partialGraph` is meant to cover. If so,
a note in the README would help.

## The workspace

| File | What it does |
|---|---|
| `third_party/tool_data.bzl` | Module extension that generates `@tool_data` with `version.txt` = `tool version <N>`. |
| `MODULE.bazel` | Sets `tool_data.version(version = "1")` and registers `//toolchain:demo_toolchain`. |
| `toolchain/BUILD.bazel` | `toolchain_type`, and a toolchain whose data file is `@tool_data//:version.txt`. |
| `toolchain/defs.bzl` | `demo_toolchain` (returns `ToolchainInfo(data = ...)`), and `reader`, a rule with `toolchains = [...]` and no label attribute that points at the toolchain. |
| `app/BUILD.bazel` | `//app:bin`, a `reader` that copies the toolchain's data file into `bin.txt`. |
| `.bazelrc` | `--lockfile_mode=off`, so that Bazel does not rewrite `MODULE.bazel.lock` between checkouts. |

Branches:

- `main`: the workspace above.
- `bump-tool-version`: one commit that changes `version = "1"` to `version = "2"` in `MODULE.bazel`.
  This is like a real toolchain upgrade. `//app:bin` then builds `tool version 2` instead of `tool version 1`.

`MODULE.bazel` is graph-defining, so `--partialGraph` cannot derive the change and hashes in full. The
script runs both revisions without `--baseHashes` anyway, so every partial-graph file is a full generation.

## Run it

Needs `git`, `curl`, and `bazelisk` (or `bazel`) on the `PATH`.

```bash
./repro.sh                         # downloads bazel-diff 83.0.0 into .repro/bin
BAZEL_DIFF_VERSION=82.0.0 ./repro.sh
BAZEL_DIFF=/path/to/bazel-diff ./repro.sh
```

The script runs in this checkout. It needs a clean working tree, because `--partialGraph` hashes the
working tree as it is. It checks out each branch in turn and returns to the starting branch when it ends.
For each of `main` and `bump-tool-version`, it:

1. builds `//app:bin` and prints its output;
2. runs `generate-hashes --fineGrainedHashExternalRepos=@tool_data`, with and without `--partialGraph`;
3. runs `get-impacted-targets` for each mode and checks whether `//app:bin` is impacted.

It exits 1 when the two modes disagree. Hash files and logs stay in `.repro/out`.

## Result

```text
== What //app:bin builds
main: tool version 1
bump-tool-version: tool version 2

== Impacted targets, default mode
  //app:bin
  //toolchain:demo_toolchain
  //toolchain:demo_toolchain_impl
  @tool_data//:version.txt

== Impacted targets, partial mode (--partialGraph, full generation)
  //toolchain:demo_toolchain
  //toolchain:demo_toolchain_impl
  @tool_data//:version.txt

== Result
//app:bin selected: default mode=yes, --partialGraph=no
The two modes select different targets, and the output of //app:bin changed.
```

The output of `//app:bin` changes, so we expected both modes to select it.

The dependency data shows the difference. With `-d edges.json`, the default mode records
`//app:bin -> [//toolchain:demo_toolchain, //toolchain:demo_toolchain_impl]`.
The partial-graph recipe (`metadata.partialGraph.rules["//app:bin"]`) has no dependencies.

Control: without `--fineGrainedHashExternalRepos`, **neither** mode selects `//app:bin`. That is
the query-mode limit of #419. So the two modes only disagree when fine-grained repositories are in use.

## Possible cause

Our reading of the v82.0.0 and v83.0.0 sources. It may be incomplete:

- `src/bazel/toolchain_readers.rs` adds "positive implementation edges for ordinary readers that Bazel
  resolves at analysis time" (PR #651). `supplier_inputs` keeps the implementations that reach a
  fine-grained repository, which is why the toolchain data comes from `@tool_data` here.
- `src/bazel.rs` records those edges only when
  `observe = physical_sources && !use_cquery && isolated_dependency_root.is_none() && !fine_grained_external_repos.is_empty() && root_mapping.is_some()`.
- `src/hash.rs` passes `physical_sources = options.partial_tree.is_none() && options.content_hashes.is_none() && options.modified_filepaths.is_empty()`.
  `--partialGraph` sets `partial_tree`, so `observe` is false, and the reader edges are never recorded.
  A derivation reuses these recipes, so it misses the same targets.
- `observe_repository_inputs` in `src/hash.rs` is also off under `--partialGraph`. It may cause other
  differences; this reproduction does not test it.
- The partial-graph benchmark probably runs without fine-grained repositories, where `observe` is
  false in both modes and the modes agree.

## Impact on a real workspace

We found this in a large monorepo that passes `--fineGrainedHashExternalReposFile` with every reachable
external repository. There, 4,746 of about 141,000 rules had toolchain links only in the default mode.

```
lockfile bump of one module extension
   -> ... -> rules_foreign_cc built-cmake toolchain   CHANGED (both modes)
                  ^
                  | toolchain link (default mode only)
                  |
      4 targets that resolve the cmake, ninja or make toolchains
                  ^
                  |
      16 targets that depend on them

default mode: 20 targets impacted      --partialGraph (full generation on both sides): none of them
```

When `--partialGraph` hashes choose what CI tests, a real toolchain upgrade can change these targets
without CI testing them.
