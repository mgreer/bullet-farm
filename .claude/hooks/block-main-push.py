#!/usr/bin/env -S uv run --offline --script
# /// script
# requires-python = ">=3.12"
# dependencies = []
# ///
"""PreToolUse hook (Bash): stop agents pushing to main, force-pushing or merging PRs.

The repo is on GitHub Free, so nothing server-side protects `main` (a "convention only"
setup). This hook is the guard for agent sessions. It reads
the hook JSON on stdin, parses `tool_input.command` like a shell would (quotes,
operators, heredocs, `cd`, wrappers), and exits 2 with a reason to block.

Scope: it catches the ways an agent plausibly runs these commands. Deliberate
evasion (aliases, `$g push`, writing a script then running it) is out of scope.
If the hook itself crashes on a command that mentions `git push` or `gh`, it
blocks; otherwise it lets the command run.

Start it through block-main-push.sh: that runs it with `uv run --offline --script` and refuses a git push or gh
command itself when uv is missing or cannot start it (fail closed).
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys

def _factory_values() -> dict[str, str]:
    """Project values from factory.yaml, read with a tiny line scan: no YAML library, no yq.

    The default branch, the owner's short name and the rules file; the engine defaults apply when the file
    or a key is missing. FACTORY_DEFAULT_BRANCH wins over the file.
    """
    out = {"default_branch": "main", "short_name": "the owner", "rules_file": "CLAUDE.md"}
    root = os.environ.get("CLAUDE_PROJECT_DIR") or os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
    try:
        with open(os.path.join(root, "factory.yaml"), encoding="utf-8") as f:
            for line in f:
                m = re.match(r"\s+(default_branch|short_name|rules_file):\s*(\S.*?)\s*(#.*)?$", line)
                if m:
                    out[m.group(1)] = m.group(2).strip("\"'")
    except OSError:
        pass
    if os.environ.get("FACTORY_DEFAULT_BRANCH"):
        out["default_branch"] = os.environ["FACTORY_DEFAULT_BRANCH"]
    return out


_FACTORY = _factory_values()
PROTECTED = _FACTORY["default_branch"]
SHELLS = {"bash", "sh", "zsh", "dash"}
CONTROL = {";", "&&", "||", "|", "&", "|&", "(", ")", "{", "}", "\n", ";;"}
REDIRECTS = {">", ">>", "<", ">&", "<&", "&>", "&>>", ">|", "<>", "<<<"}
KEYWORDS = {"if", "then", "else", "elif", "fi", "do", "done", "while", "until", "for", "in",
            "case", "esac", "!", "time"}
# wrappers: name -> number of positional args to skip after options
WRAPPERS = {"command": 0, "builtin": 0, "exec": 0, "nohup": 0, "sudo": 0, "env": 0,
            "xargs": 0, "nice": 0, "caffeinate": 0, "stdbuf": 0, "ionice": 0, "timeout": 1}
WRAPPER_VALUE_OPTS = {"-n", "-u", "-g", "-s", "-k", "-C",
                      "--signal", "--kill-after", "--user", "--group", "--adjustment"}
UNKNOWN = object()  # directory we can't resolve (e.g. `cd $X`)

HEREDOC = re.compile(r"<<-?[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1[^\n]*\n(.*?)^[ \t]*\2[ \t]*$",
                     re.S | re.M)
GH_WRITE_PATHS = (
    re.compile(r"pulls/[^/\s]+/merge\b"),        # merge a PR
    re.compile(r"repos/[^/\s]+/[^/\s]+/merges\b"),  # merge a branch into another
    re.compile(r"git/refs/heads/" + PROTECTED + r"\b"),  # move/force the main ref
)
GH_GRAPHQL_MUTATIONS = re.compile(
    r"\b(mergePullRequest|enablePullRequestAutoMerge|mergeBranch|updateRef|updateRefs)\b")


class Blocked(Exception):
    pass


def block(reason: str) -> None:
    raise Blocked(reason)


# ---------------------------------------------------------------- parsing

def preprocess(command: str) -> str:
    command = command.replace("\\\r\n", " ").replace("\\\n", " ")  # line continuations
    # Drop heredoc bodies (commit messages, PR bodies, files): they're data, not commands.
    return HEREDOC.sub(lambda m: m.group(0).split("\n", 1)[0] + "\n", command)


def tokenize(command: str) -> list[str]:
    lex = shlex.shlex(command, posix=True, punctuation_chars=";&|()<>\n")
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    out: list[str] = []
    for tok in lex:
        # shlex merges runs of punctuation (e.g. ");" or "|&&"); split them into operators.
        if tok and all(ch in PUNCT for ch in tok):
            out.extend(OPERATOR.findall(tok))
        else:
            out.append(tok)
    return out


PUNCT = set(";&|()<>\n")
OPERATOR = re.compile(r"&>>|<<<|<<-|&&|\|\||;;|\|&|>>|>&|<&|&>|>\||<>|<<|[;&|()<>\n]")


def simple_commands(tokens: list[str]) -> list[list[str]]:
    """Split tokens at control operators; drop redirections and their targets."""
    out: list[list[str]] = [[]]
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if t in CONTROL or t == "$":
            out.append([])
        elif t in REDIRECTS or t.startswith("<<"):
            cur = out[-1]
            if cur and cur[-1].isdigit():  # fd number, as in 2>&1
                cur.pop()
            i += 1  # skip the redirect target
        else:
            out[-1].append(t)
        i += 1
    return [c for c in out if c]


def strip_prefixes(tokens: list[str]) -> list[str]:
    i = 0
    while i < len(tokens):
        t = tokens[i]
        name = os.path.basename(t)
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", t) or t in KEYWORDS:
            i += 1
        elif name in WRAPPERS:
            i += 1
            while i < len(tokens) and tokens[i].startswith("-"):
                # options that take a separate value: nice -n 5, sudo -u x, timeout -s KILL, env -u X
                i += 2 if tokens[i] in WRAPPER_VALUE_OPTS else 1
            i += WRAPPERS[name]
        else:
            break
    return tokens[i:]


# ---------------------------------------------------------------- git

def run_git(args: list[str], cwd: object) -> str:
    if cwd is UNKNOWN:
        return ""
    try:
        out = subprocess.run(["git", *args], cwd=cwd if isinstance(cwd, str) else None,
                             capture_output=True, text=True, timeout=5, check=False)
        return out.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def current_branch_is_protected(cwd: object, why: str, check_upstream: bool = True) -> None:
    """Block if the push could land on main via the current branch.

    `check_upstream=False` is for an explicit `HEAD`/`@` refspec: git pushes that to the
    remote branch with the current branch's *name*, not to its upstream.
    """
    if cwd is UNKNOWN:
        block(f"{why} from a directory the hook can't resolve")
    branch = run_git(["branch", "--show-current"], cwd)
    if branch == PROTECTED:
        block(f"{why} while on `{PROTECTED}`")
    if check_upstream:
        upstream = run_git(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], cwd)
        if upstream.split("/", 1)[-1] == PROTECTED:
            block(f"{why} while the current branch tracks `{upstream}`")
    if not branch:
        block(f"{why} from a detached HEAD or unknown branch")


def git_subcommand(
    tokens: list[str], cwd: object
) -> tuple[str | None, list[str], object, list[str]]:
    """Return (subcommand, its args, directory, `-c key=value` options given to git)."""
    overrides: list[str] = []
    i = 1
    while i < len(tokens):
        t = tokens[i]
        if t in ("-C", "-c", "--git-dir", "--work-tree", "--namespace"):
            if t == "-C" and i + 1 < len(tokens):
                cwd = resolve_dir(tokens[i + 1], cwd)
            if t == "-c" and i + 1 < len(tokens):
                overrides += ["-c", tokens[i + 1]]
            i += 2
        elif t.startswith("-"):
            i += 1
        else:
            return t, tokens[i + 1:], cwd, overrides
    return None, [], cwd, overrides


PUSH_OPTS_WITH_VALUE = {"--repo", "--receive-pack", "--exec", "-o", "--push-option"}


def normalized_dst(refspec: str) -> str:
    ref = refspec.lstrip("+")
    dst = ref.split(":", 1)[1] if ":" in ref else ref
    for prefix in ("refs/heads/", "heads/"):
        dst = dst.removeprefix(prefix)
    return dst


def git_config(key: str, cwd: object, overrides: list[str], all_values: bool = False,
               as_bool: bool = False) -> list[str]:
    """Values of a git config key as seen from `cwd`, including `git -c` overrides.

    `as_bool` has git normalize booleans (`yes`, `on`, `1`, a bare key) to `true`/`false`.
    """
    flag = "--get-all" if all_values else "--get"
    typ = ["--type=bool"] if as_bool else []
    out = run_git([*overrides, "config", *typ, flag, key], cwd)
    return [v for v in out.splitlines() if v]


def push_remote(remote: str | None, cwd: object, overrides: list[str]) -> str:
    """The remote a push with no refspec goes to (git's own lookup order)."""
    if remote:
        return remote
    branch = run_git(["branch", "--show-current"], cwd)
    for key in (f"branch.{branch}.pushRemote", "remote.pushDefault", f"branch.{branch}.remote"):
        values = git_config(key, cwd, overrides)
        if values:
            return values[-1]
    return "origin"


def config_could_push_main(remote: str | None, cwd: object, overrides: list[str]) -> None:
    """Block a push with no refspec whose destination comes from config and may be main.

    `push.default=matching` pushes every local branch that has a same-named remote branch,
    including local `main` (worktrees share refs). `remote.<name>.push` overrides
    push.default and can name main, or a wildcard or `:` that includes it.
    `remote.<name>.mirror=true` makes the push act like `--mirror`: every local ref,
    including `main`.
    """
    why = "`git push` with no refspec"
    if (git_config("push.default", cwd, overrides) or [""])[-1] == "matching":
        block(f"{why} while push.default=matching would also push `{PROTECTED}`")
    name = push_remote(remote, cwd, overrides)
    if (git_config(f"remote.{name}.mirror", cwd, overrides, as_bool=True) or [""])[-1] == "true":
        block(f"{why} while remote.{name}.mirror=true would push every ref, incl. `{PROTECTED}`")
    for spec in git_config(f"remote.{name}.push", cwd, overrides, all_values=True):
        dst = normalized_dst(spec)
        if dst in (PROTECTED, "") or "*" in dst:
            block(f"{why} while remote.{name}.push=`{spec}` could push `{PROTECTED}`")


def check_git_push(args: list[str], cwd: object, overrides: list[str] | None = None) -> None:
    positionals: list[str] = []
    delete = False
    repo_opt: str | None = None
    i = 0
    while i < len(args):
        a = args[i]
        if a == "--":
            positionals.extend(args[i + 1:])
            break
        if a.startswith("--"):
            name = a.split("=", 1)[0]
            if name.startswith("--force"):
                block(f"force push ({a})")
            # git accepts any unique prefix of a long option (`--mirr`, `--al`): block
            # every prefix of length >= 4.
            if len(name) >= 4 and any(f.startswith(name) for f in ("--all", "--mirror", "--branches")):
                block(f"`git push {a}` would push {PROTECTED}")
            if name == "--delete":
                delete = True
            is_repo = len(name) >= 4 and "--repo".startswith(name)  # --rep, --repo
            if is_repo:
                if "=" in a:
                    repo_opt = a.split("=", 1)[1]
                elif i + 1 < len(args):
                    repo_opt = args[i + 1]
            # Abbreviated value-taking options (`--push-opt x`) also consume the next arg.
            takes_value = name in PUSH_OPTS_WITH_VALUE or (
                len(name) >= 4 and any(o.startswith(name) for o in PUSH_OPTS_WITH_VALUE if o.startswith("--"))
            )
            if (takes_value or is_repo) and "=" not in a:
                i += 1
        elif a.startswith("-") and len(a) > 1:
            if a.startswith("-o"):  # -o<value>: push option, value may contain any letters
                if a == "-o":
                    i += 1
            else:
                if "f" in a[1:]:
                    block(f"force push ({a})")
                if "d" in a[1:]:
                    delete = True
        else:
            positionals.append(a)
        i += 1

    # With --repo, git treats every positional as a refspec; otherwise the first is the remote.
    refspecs = positionals if repo_opt is not None else positionals[1:]
    if not refspecs:
        current_branch_is_protected(cwd, "`git push` with no refspec")
        config_could_push_main(
            repo_opt if repo_opt is not None else (positionals[0] if positionals else None), cwd, overrides or []
        )
    for r in refspecs:
        if r.startswith("+"):
            block(f"force push via refspec `{r}`")
        dst = normalized_dst(r)
        if r == ":" or dst == "":
            block("matching push (`:`) would push every branch, including main")
        if "*" in dst:
            block(f"wildcard refspec `{r}` would push {PROTECTED}")
        if dst == PROTECTED or (delete and r == PROTECTED):
            block(f"push to `{PROTECTED}` (refspec `{r}`)")
        if r in ("HEAD", "@"):
            current_branch_is_protected(cwd, f"`git push <remote> {r}`", check_upstream=False)
        elif "$" in r or "`" in r:
            current_branch_is_protected(cwd, f"`git push <remote> {r}`")


# ---------------------------------------------------------------- gh

def gh_api_method(args: list[str]) -> str:
    method = None
    has_fields = False
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-X", "--method") and i + 1 < len(args):
            method = args[i + 1].upper()
            i += 1
        elif a.startswith("--method="):
            method = a.split("=", 1)[1].upper()
        elif a.startswith("-X") and len(a) > 2:
            method = a[2:].upper()
        elif a in ("-f", "-F", "--field", "--raw-field", "--input") or a.startswith(("--field=", "--raw-field=")):
            has_fields = True
        i += 1
    return method or ("POST" if has_fields else "GET")


def graphql_text(args: list[str], cwd: object) -> str:
    parts = []
    for i, a in enumerate(args):
        val = a
        if a in ("-f", "-F", "--field", "--raw-field") and i + 1 < len(args):
            val = args[i + 1]
        if val.startswith("query=@"):  # query loaded from a file
            path = val[len("query=@"):]
            base = cwd if isinstance(cwd, str) else os.getcwd()
            try:
                with open(os.path.join(base, path), encoding="utf-8") as fh:
                    val = fh.read()
            except OSError:
                block("GraphQL query from a file the hook can't read")
        parts.append(val)
    return " ".join(parts)


def check_gh(tokens: list[str], cwd: object) -> None:
    args = tokens[1:]
    words: list[str] = []
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-R", "--repo", "--hostname"):
            i += 2
            continue
        if not a.startswith("-"):
            words.append(a)
        i += 1
    if words[:2] == ["pr", "merge"]:
        block("`gh pr merge`")
    if words[:1] == ["api"]:
        if "graphql" in words:
            if GH_GRAPHQL_MUTATIONS.search(graphql_text(args, cwd)):
                block("GraphQL mutation that merges or moves refs")
            return
        if gh_api_method(args) != "GET":
            joined = " ".join(words)
            for p in GH_WRITE_PATHS:
                if p.search(joined):
                    block(f"`gh api` write to `{p.pattern}`")


# ---------------------------------------------------------------- driver

def resolve_dir(target: str, cwd: object) -> object:
    if cwd is UNKNOWN or "$" in target or "`" in target or target in ("-", ""):
        return UNKNOWN
    target = os.path.expanduser(target)
    base = cwd if isinstance(cwd, str) else os.getcwd()
    return os.path.normpath(os.path.join(base, target))


def check_command(command: str, cwd: object, depth: int = 0) -> None:
    if depth > 4:
        return
    for cmd in simple_commands(tokenize(preprocess(command))):
        cmd = strip_prefixes(cmd)
        if not cmd:
            continue
        prog = os.path.basename(cmd[0])
        if prog in ("cd", "pushd"):
            cwd = resolve_dir(cmd[1] if len(cmd) > 1 else "~", cwd)
        elif prog in SHELLS:
            for j, t in enumerate(cmd[1:], start=1):
                if re.fullmatch(r"-[a-zA-Z]*c[a-zA-Z]*", t) and j + 1 < len(cmd):
                    check_command(cmd[j + 1], cwd, depth + 1)
                    break
        elif prog == "eval":
            check_command(" ".join(cmd[1:]), cwd, depth + 1)
        elif prog == "git":
            sub, args, gcwd, overrides = git_subcommand(cmd, cwd)
            if sub == "push":
                check_git_push(args, gcwd, overrides)
        elif prog == "gh":
            check_gh(cmd, cwd)


def fallback(command: str) -> None:
    """Used only when the command can't be parsed (e.g. unbalanced quotes)."""
    if re.search(r"\bgit\b[^\n]*\bpush\b[^\n]*(\b" + PROTECTED + r"\b|--force|\s-\w*f\b|\s\+)", command):
        block("unparseable `git push` that may target main or force-push")
    if re.search(r"\bgh\b[^\n]*\bpr\s+merge\b", command):
        block("unparseable `gh pr merge`")


def main() -> int:
    try:
        data = json.load(sys.stdin)
    except (json.JSONDecodeError, ValueError):
        return 0
    tool_input = data.get("tool_input") if isinstance(data, dict) else None
    command = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(command, str) or not command.strip():
        return 0
    cwd = data.get("cwd")
    cwd = cwd if isinstance(cwd, str) and os.path.isdir(cwd) else os.getcwd()
    try:
        try:
            check_command(command, cwd)
        except ValueError:  # shlex: unbalanced quotes
            fallback(command)
    except Blocked as b:
        print(
            f"Blocked by .claude/hooks/block-main-push.py: {b}\n"
            f"Agents never push to {PROTECTED}, force-push, or merge PRs (rule 10 of the factory rules, factory/prompts/rules.md in the engine). "
            f"Push your feature branch and open a PR; {_FACTORY['short_name']} merges.",
            file=sys.stderr,
        )
        return 2
    except Exception as e:  # noqa: BLE001 - fail closed only for risky commands
        if re.search(r"\bgit\b[\s\S]*\bpush\b|\bgh\b", command):
            print(f"block-main-push.py crashed ({e!r}); blocking a git push / gh command to be safe.",
                  file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
