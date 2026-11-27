set positional-arguments
set shell := ["bash", "-euo", "pipefail", "-c"]

# Per-machine LLVM_* values come from each host's Home Manager config in
# nix-config; the defaults here are conservative fallbacks for other machines.

# This repo holds the tools. Recipes act on the LLVM checkout you ran just in, which
# finds this file by searching parent folders: llvm-project/, or a second checkout under
# trees/. From this folder they act on llvm-project/. Each checkout has its own build.
tools := source_directory()
here := shell('git -C "$1" rev-parse --show-toplevel 2>/dev/null || true', invocation_directory())
# Exported so a recipe that calls just stays on the same checkout.
export LLVM_SOURCE := env("LLVM_SOURCE", if path_exists(here / "llvm") == "true" { here } else { tools / "llvm-project" })
source := LLVM_SOURCE

# One build per checkout, configured by cmake/dev.cmake. LLVM's .gitignore ignores build*.
# On macOS, keep Spotlight out of it by adding this repo under System Settings > Spotlight
# > Search Privacy.
build_dir := env("LLVM_BUILD", source / "build" / "dev")
jobs := env("LLVM_JOBS", "10")
link_jobs := env("LLVM_LINK_JOBS", "1")
test_jobs := env("LLVM_TEST_JOBS", num_cpus())

# On Linux hosts that set LLVM_MEMORY_MAX, builds and tests run in their own
# systemd scope: the kernel and systemd-oomd then stop the build, not services.
memory_high := env("LLVM_MEMORY_HIGH", "infinity")
memory_max := env("LLVM_MEMORY_MAX", "")
limit := if os() != "linux" { "" } else if memory_max == "" { "" } else { "systemd-run --user --scope --quiet --collect -p MemoryHigh=" + quote(memory_high) + " -p MemoryMax=" + quote(memory_max) + " -p ManagedOOMMemoryPressure=kill --" }

# Builds take turns across worktrees: one already uses every core, and two links
# at once can exhaust memory. A waiting build says so, then starts when it can.
lockfile := env("LLVM_BUILD_LOCK", cache_directory() / "llvm-dev" / "build.lock")
# Builds and tests run at low CPU priority, so the rest of the machine stays responsive.
nice := "nice -n 10"

# Paths relative to the worktree let every worktree reuse the others' ccache
# entries, since each is laid out the same way. Debug info from a shared entry
# names the worktree that compiled it first.
export CCACHE_BASEDIR := source
export CCACHE_NOHASHDIR := "1"

default:
    @just --list

# Configures a checkout the first time a recipe needs its build, so no agent has to.
_ready:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ ! -d {{ quote(source / "llvm") }} ]]; then
      echo "no LLVM checkout at "{{ quote(source) }}": run just in llvm-project or one of its worktrees" >&2
      exit 1
    fi
    if [[ ! -f {{ quote(build_dir / "build.ninja") }} ]]; then
      echo "first use of this checkout: configuring its build" >&2
      just configure >&2
    fi
    if [[ ! -e {{ quote(source / "compile_commands.json") }} && -e {{ quote(build_dir / "compile_commands.json") }} ]]; then
      just --quiet compdb
    fi

# Runs a build under the shared lock, at low priority and inside the memory limit.
_build *cmd:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p {{ quote(parent_directory(lockfile)) }}
    if ! flock -n {{ quote(lockfile) }} true; then
      echo "waiting for another worktree to finish building" >&2
    fi
    echo "$*" >&2
    exec flock {{ quote(lockfile) }} {{ nice }} {{ limit }} "$@"

# Show the tools and this machine's settings; no builds or configuration changes.
doctor:
    #!/usr/bin/env bash
    set -euo pipefail
    command -v clang clangd cmake ninja ccache flock python3 z3 creduce hyperfine alive2-mcp
    echo "checkout: "{{ quote(source) }}
    echo "build: "{{ quote(build_dir) }}
    echo "jobs: "{{ quote(jobs) }}" compile, "{{ quote(link_jobs) }}" link, "{{ quote(test_jobs) }}" test"
    if [[ $(uname -s) == Linux ]]; then
      echo "memory limit: "{{ quote(if memory_max == "" { "none" } else { memory_high + " high, " + memory_max + " max" }) }}
      echo "perf_event_paranoid: $(</proc/sys/kernel/perf_event_paranoid)"
    else
      /usr/bin/xcrun --find lldb
    fi

# Built tools reference this flake's Nix store paths: after `nix flake update`,
# reconfigure and rebuild before garbage-collecting the old shell.
# Extra arguments are ordinary CMake -D options.
configure *args:
    #!/usr/bin/env bash
    set -euo pipefail
    platform=()
    if [[ $(uname -s) == Linux ]]; then
      # Split DWARF keeps debug info out of links: less link time, memory and disk.
      platform=(-DLLVM_USE_LINKER=lld -DLLVM_USE_SPLIT_DWARF=ON
        "-DCMAKE_BUILD_RPATH=${LLVM_DEV_RUNTIME_LIBRARY_PATH//:/;}")
    else
      platform=("-DXcode_Iconv_LIBRARY=$LLVM_DEV_ICONV_LIBRARY")
    fi
    cmake -S {{ quote(source + "/llvm") }} -B {{ quote(build_dir) }} -G Ninja \
      -C {{ quote(tools / "cmake" / "dev.cmake") }} \
      -UCMAKE_PROJECT_LLVM_INCLUDE -UHAVE_LIBPFM_INITIALIZE '-UHAVE_PERFMON_*' \
      -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
      "-DCMAKE_C_COMPILER_LAUNCHER=$(command -v ccache)" \
      "-DCMAKE_CXX_COMPILER_LAUNCHER=$(command -v ccache)" \
      "-DPython3_EXECUTABLE=$(command -v python3)" \
      -DLLVM_PARALLEL_COMPILE_JOBS={{ quote(jobs) }} \
      -DLLVM_PARALLEL_TABLEGEN_JOBS={{ quote(jobs) }} \
      -DLLVM_PARALLEL_LINK_JOBS={{ quote(link_jobs) }} "${platform[@]}" "$@"

build *targets="opt": _ready
    @just _build cmake --build {{ quote(build_dir) }} --parallel {{ quote(jobs) }} --target "$@"

middle-tools: _ready
    @just _build cmake --build {{ quote(build_dir) }} --parallel {{ quote(jobs) }} --target opt llvm-as llvm-dis llvm-link llvm-diff llvm-extract llvm-reduce FileCheck count not split-file llvm-config

# Path is relative to llvm-project/. Build needed tools first; no hidden builds.
test path *args: _ready
    {{ nice }} {{ limit }} python3 {{ quote(build_dir + "/bin/llvm-lit") }} -sv -j {{ quote(test_jobs) }} --timeout 120 {{ quote(source) }}/"$1" "${@:2}"

run tool *args: _ready
    @{{ quote(build_dir + "/bin") }}/"$1" "${@:2}"

# Links the build's compile_commands.json at the checkout's root, where clangd finds it.
compdb:
    @test ! -e {{ quote(source / "compile_commands.json") }} || test -L {{ quote(source / "compile_commands.json") }}
    ln -sfn "$(realpath {{ quote(build_dir + "/compile_commands.json") }})" {{ quote(source / "compile_commands.json") }}

# Uses this checkout's opt for -passes; proofs run on alive2.llvm.org.
# Alive2 on IR: `just alive verify -passes gvn x.ll`; -opt upstream runs trunk instead.
alive *args:
    #!/usr/bin/env bash
    set -euo pipefail
    cd {{ quote(invocation_directory()) }} # IR paths are relative to where you ran just
    exec alive2-mcp -opt {{ quote(build_dir + "/bin/opt") }} "$@"

# Every harness starts this through bin/alive-mcp, from its global config in nix-config.
# The Alive2 MCP server for the checkout you ran just in.
alive-mcp:
    @cd {{ quote(invocation_directory()) }} && just --justfile {{ quote(justfile()) }} alive

# llvm-reduce keeps each cut only if Alive2 still calls the result incorrect, so
# it never shrinks into IR that merely fails to parse.
# Shrink IR that passes miscompile: `just reduce gvn big.ll` writes big.reduced.ll;
# extra arguments go to `alive verify`, e.g. `-opt upstream` to reduce against trunk.
reduce passes file *alive: _ready
    #!/usr/bin/env bash
    set -euo pipefail
    just build llvm-reduce opt >&2
    cd {{ quote(invocation_directory()) }}
    test=$(mktemp "${TMPDIR:-/tmp}/reduce-test.XXXXXX")
    trap 'rm -f "$test"' EXIT
    extra=""
    if (($# > 2)); then extra=$(printf ' %q' "${@:3}"); fi
    # No pipefail here: alive exits 1 for incorrect, and grep's status decides.
    printf '#!/usr/bin/env bash\njust --justfile %q alive verify%s -passes %q "$1" 2>/dev/null | head -1 | grep -q "^incorrect "\n' \
      {{ quote(justfile()) }} "$extra" "$1" > "$test"
    chmod +x "$test"
    if ! "$test" "$2"; then
      echo "$2 is not miscompiled by -passes=$1, so there is nothing to reduce" >&2
      exit 1
    fi
    out="${2%.ll}.reduced.ll"
    {{ quote(build_dir / "bin/llvm-reduce") }} --test "$test" -j 2 -o "$out" "$2" >&2
    echo "$out: $(grep -c . "$2") -> $(grep -c . "$out") lines, still miscompiled by -passes=$1"

# List which of these tools are older than the source, so tests would use stale binaries.
stale +tools: _ready
    #!/usr/bin/env bash
    set -euo pipefail
    for tool in "$@"; do
      plan=$(ninja -C {{ quote(build_dir) }} -n "$tool")
      if [[ $plan == *"no work to do"* ]]; then echo "fresh: $tool"; else echo "stale: $tool"; fi
    done

# Every harness reads AGENTS.md at the Git root, and LLVM's .gitignore ignores it there.
# The file here has another name so harnesses that search parent folders load it once.
# Once per checkout: link llvm-AGENTS.md in as the checkout's AGENTS.md.
setup:
    #!/usr/bin/env bash
    set -euo pipefail
    link={{ quote(source / "AGENTS.md") }}
    target={{ quote(tools / "llvm-AGENTS.md") }}
    if [[ -L "$link" && "$link" -ef "$target" ]]; then
      :
    elif [[ -e "$link" || -L "$link" ]]; then
      echo "$link already exists and is not a link to $target; leaving it" >&2
      exit 1
    else
      ln -s "$target" "$link"
    fi
    echo "agents started in "{{ quote(source) }}" read $target"

# Pass a ref such as upstream/main to start elsewhere.
# For two tasks at once: a second checkout at trees/<name> on branch <name>, own build.
worktree-new name base="main":
    git -C {{ quote(source) }} worktree add --quiet -b "$1" {{ quote(tools / "trees") }}/"$1" "$2"
    LLVM_SOURCE={{ quote(tools / "trees") }}/"$1" just --justfile {{ quote(justfile()) }} setup

# Remove a worktree and its build. Git refuses while it has uncommitted changes; its branch stays.
worktree-rm path:
    cd {{ quote(invocation_directory()) }} && git -C {{ quote(source) }} worktree remove "$(realpath "$1")"
