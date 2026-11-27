"""Install project-local harness configs in an llvm-project checkout or linked worktree."""

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

tools = Path(__file__).resolve().parents[1]
checkout = Path(sys.argv[1]).resolve()


def git(root, *args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).strip()


common_args = ("rev-parse", "--path-format=absolute", "--git-common-dir")
common_dir = Path(git(checkout, *common_args))
main_git_dir = Path(git(tools / "llvm-project", *common_args))
if Path(git(checkout, "rev-parse", "--show-toplevel")) != checkout or common_dir != main_git_dir:
    sys.exit(f"{checkout} must be the LLVM checkout or one of its worktrees")

command = str(tools / "bin/alive-mcp")
url = "https://godbolt.org/mcp"
servers = {"alive2": {"command": command}, "godbolt": {"url": url}}
configs = {
    ".mcp.json": {"mcpServers": {**servers, "godbolt": {"type": "http", "url": url}}},
    ".pi/mcp.json": {"mcpServers": {
        "alive2": {
            "command": command, "timeout": 900,
            "description": "Prove or refute LLVM IR transformations with Alive2",
        },
        "godbolt": {"url": url, "description": "Compile with upstream trunk compilers on Compiler Explorer"},
    }},
    ".agents/mcp_config.json": {"mcpServers": {**servers, "alive2": {"command": command, "timeoutSeconds": 900}}},
    "opencode.json": {"mcp": {"servers": {
        "alive2": {"type": "local", "command": [command]},
        "godbolt": {"type": "remote", "url": url},
    }}},
    ".codex/config.toml": f"""[mcp_servers.alive2]
command = {json.dumps(command, ensure_ascii=False)}
startup_timeout_sec = 60
tool_timeout_sec = 900

[mcp_servers.godbolt]
url = "{url}"
""",
}

# Worktrees share the generated configs. Only checkouts with these links discover them.
generated = common_dir / "llvm-dev-agents"
links = {"AGENTS.md": tools / "llvm-AGENTS.md", **{name: generated / name for name in configs}}
for name, target in links.items():
    link = checkout / name
    if not link.parent.resolve().is_relative_to(checkout):
        sys.exit(f"{link.parent} resolves outside the checkout; leaving it")
    if link.is_symlink() and link.resolve() == target:
        continue
    if link.exists() or link.is_symlink():
        sys.exit(f"{link} already exists and is not a link to {target}; leaving it")

# Keep personal harness files out of upstream changes, including in older worktrees.
exclude = common_dir / "info/exclude"
exclude.parent.mkdir(parents=True, exist_ok=True)
previous = exclude.read_text() if exclude.exists() else ""
missing = [f"/{name}" for name in links if f"/{name}" not in previous.splitlines()]
if missing:
    with exclude.open("a") as file:
        file.write("\n" + "\n".join(missing) + "\n")

for name, config in configs.items():
    target = generated / name
    content = config if isinstance(config, str) else json.dumps(config, indent=2) + "\n"
    if target.exists() and target.read_text() == content:
        continue
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=target.parent, delete=False) as file:
        file.write(content)
    os.replace(file.name, target)

for name, target in links.items():
    link = checkout / name
    link.parent.mkdir(parents=True, exist_ok=True)
    if not link.is_symlink():
        link.symlink_to(target)
print(f"Installed LLVM agent instructions and MCP configs in {checkout}")
