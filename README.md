# llvm-dev

My LLVM workspace on macOS and Linux. This repo holds the tools (a Nix flake, a justfile
and the CMake settings in `cmake/dev.cmake`); LLVM is checked out inside it. Needs Nix with flakes and direnv.

```sh
git clone https://github.com/phongndo/llvm-dev.git && cd llvm-dev
git clone https://github.com/phongndo/llvm-project.git
git -C llvm-project remote add upstream https://github.com/llvm/llvm-project.git
echo 'use flake' > .envrc && direnv allow
cd llvm-project && direnv exec . just setup
direnv exec . just middle-tools   # first build: opt, FileCheck and friends
```

Work in `llvm-project/`, one branch per fix, and start your agent there so its tools and
reviews see LLVM, not this repo:

```sh
cd ~/code/llvm-dev/llvm-project   # direnv loads the Nix shell here
git switch -c my-fix main
pi                                # or claude, codex, opencode, agy
```

Start the harness at the LLVM checkout root. `just setup` links the shared instructions
and project MCP configs there. Approve the project or its servers if your harness
prompts. Alive2 uses the checkout's `opt`, and Godbolt connects to Compiler Explorer.
`just worktree-new` installs the same configs in the new LLVM worktree.

Commit the test first, with CHECK lines from the unfixed `opt`, then the fix: the first
commit is the "before". For two tasks at once, `just worktree-new <name>` makes a second
checkout with its own build. `just` lists the rest.
