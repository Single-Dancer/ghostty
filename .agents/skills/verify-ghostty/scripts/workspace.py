"""Isolate one Git baseline and import only the requested changes."""
import argparse
from functools import lru_cache
import os
from pathlib import Path
import shutil
import subprocess
import sys


@lru_cache(maxsize=1)
def clone_env():
    # A hook's alternate index belongs to the source checkout, never the clone.
    env = os.environ.copy()
    for key in subprocess.check_output(["git", "rev-parse", "--local-env-vars"], text=True).split():
        env.pop(key, None)
    return env


def git(*args, cwd=None, **kwargs):
    return subprocess.check_output(["git", *args], cwd=cwd, env=clone_env() if cwd else None, **kwargs)


def sync_files(repo, files):
    for name in files:
        path = Path(name)
        if path.is_absolute() or not path.parts or any(p.lower() in ("..", ".git") for p in path.parts):
            sys.exit(f"Expected a repository-relative file: {name}")
        dest = repo / path
        if path.resolve() != Path.cwd() / path or dest.resolve() != dest or not path.is_file():
            sys.exit(f"Expected a regular file without symlinks: {name}")
        if subprocess.run(["git", "check-ignore", "-q", "--", str(path)]).returncode != 1:
            sys.exit(f"Refusing ignored file: {name}")
        if dest.exists() and not git("--literal-pathspecs", "ls-files", "--", str(path), cwd=repo):
            sys.exit(f"Untracked file already exists in isolated checkout: {name}")
        git("--literal-pathspecs", "diff", "--quiet", "--", str(path), cwd=repo)
    for name in files:
        dest = repo / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(name, dest)
    if files:
        git("--literal-pathspecs", "add", "--", *files, cwd=repo)


def main(work, proof):
    parser = argparse.ArgumentParser(prog="session")
    parser.add_argument("command", choices=["isolate", "sync"])
    parser.add_argument("--reuse-kit", action="store_true", help="copy existing GhosttyKit and zig-out")
    parser.add_argument("--staged", action="store_true", help="import the complete index instead of individual files")
    parser.add_argument("files", nargs="*")
    args = parser.parse_intermixed_args()
    if args.command == "sync" and (args.staged or args.reuse_kit or not args.files):
        parser.error("sync expects one or more file names only")
    if args.staged and args.files:
        parser.error("choose --staged or explicit files")
    repo = work / "repo"
    root = Path(git("rev-parse", "--show-toplevel", text=True).strip()).resolve()
    head = git("rev-parse", "HEAD", text=True).strip()
    if root != Path.cwd() or work in root.parents:
        sys.exit("Run from the original checkout root")
    if args.command == "isolate":
        if repo.exists() or repo.is_symlink():
            sys.exit("This run already has a checkout. Use session sync or start a fresh run.")
        baseline = proof / "baseline.txt"
        if not baseline.exists():
            baseline.write_text(head + "\n" + git("status", "-sb", "-uall", text=True))
        elif not baseline.read_text().startswith(head + "\n"):
            sys.exit("HEAD differs from the recorded baseline. Start a fresh run.")
        git("clone", "--quiet", "--local", "--shared", "--no-checkout", "--", str(root), str(repo), cwd=work)
        git("checkout", "--quiet", "--detach", head, cwd=repo)
        if args.reuse_kit:
            for directory in ("macos/GhosttyKit.xcframework", "zig-out"):
                shutil.copytree(directory, repo / directory, symlinks=True)
        if args.staged:
            patch = git("diff", "--cached", "--binary", "--no-ext-diff", "--no-textconv", "HEAD")
            if patch:
                git("apply", "--index", "-", cwd=repo, input=patch)
    elif (repo.is_symlink() or not (repo / ".git").is_dir()
          or git("rev-parse", "HEAD", cwd=repo, text=True).strip() != head
          or Path(git("remote", "get-url", "origin", cwd=repo, text=True).strip()) != root):
        sys.exit("Source checkout or HEAD changed. Start a fresh run.")
    sync_files(repo, args.files)
    (proof / "isolated-files.txt").write_bytes(git("diff", "--cached", "--stat", "HEAD", cwd=repo))
    print(repo)
