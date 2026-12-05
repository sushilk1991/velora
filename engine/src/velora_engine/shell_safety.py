"""Shell command AST risk classifier for Velora Action Mode.

Classifies `/bin/zsh -lc` commands into three tiers using `shlex` tokenization
and pipeline/chain splitting:

- ``safe``:    Read-only inspection and local test/build commands.
- ``confirm``: Side-effectful mutations, network uploads, process kills,
               arbitrary interpreters, or unparseable syntax (treated as
               ``sends=True`` so CLI callers must explicitly consent).
- ``blocked``: Catastrophic filesystem/disk wipes, remote pipe-to-shell
               execution (``curl ... | sh``), or credential exfiltration.
"""

from __future__ import annotations

from dataclasses import dataclass
import re
import shlex

from .cleanup import neutralize_control_tokens

MAX_SHELL_COMMAND_CHARS = 600
MAX_SHELL_TIMEOUT_S = 30
DEFAULT_SHELL_TIMEOUT_S = 15

# Commands that are inherently read-only when invoked without output redirection
# or destructive flags.
_READONLY_COMMANDS = frozenset((
    "basename", "cal", "cat", "cut", "date", "df", "diff", "dirname", "du",
    "echo", "fd", "file", "grep", "head", "hostname", "id", "jq", "ls",
    "mdfind", "mdls", "pbpaste", "printf", "ps", "pwd", "readlink", "realpath",
    "rg", "sort", "stat", "sw_vers", "sysctl", "tail", "tr", "tree", "uname",
    "uniq", "uptime", "wc", "which", "whoami",
))

_SAFE_GIT_SUBCOMMANDS = frozenset((
    "branch", "diff", "grep", "log", "ls-files", "remote", "rev-parse",
    "show", "status", "tag",
))

_SAFE_GH_SUBCOMMANDS = frozenset((
    ("issue", "list"), ("issue", "status"), ("issue", "view"),
    ("pr", "checks"), ("pr", "diff"), ("pr", "list"), ("pr", "status"), ("pr", "view"),
    ("repo", "view"), ("run", "list"), ("run", "view"), ("status", ""),
))

_SAFE_BREW_SUBCOMMANDS = frozenset((
    "deps", "info", "leaves", "list", "outdated", "search", "services",
))

_SAFE_TMUX_SUBCOMMANDS = frozenset((
    "capture-pane", "list-panes", "list-sessions", "list-windows", "ls",
))

_SAFE_DOCKER_SUBCOMMANDS = frozenset((
    "images", "info", "inspect", "logs", "ps", "stats", "version",
))

_SHELL_INTERPRETERS = frozenset((
    "sh", "bash", "zsh", "dash", "ksh", "fish", "eval", "source", ".",
))

_NETWORK_FETCHERS = frozenset(("curl", "wget", "http", "xh"))

_CATASTROPHIC_PATTERNS = (
    # Remote pipe to shell: curl/wget ... | sh/bash/zsh
    re.compile(r"\b(?:curl|wget)\b[^|;]*\|\s*(?:sudo\s+)?(?:sh|bash|zsh|dash|python3?|perl|ruby)\b", re.I),
    # Recursive root/home/wildcard delete
    re.compile(r"\brm\b[^;&|]*-(?:[a-zA-Z]*r[a-zA-Z]*f|[a-zA-Z]*f[a-zA-Z]*r)\b[^;&|]*(?:\s+(?:/|/\*|~|~/\*|\$HOME|\*)\s*(?:$|[;&|]))"),
    # Fork bomb
    re.compile(r":\(\)\s*\{\s*:\s*\|\s*:\s*&\s*\}\s*;\s*:"),
    # Raw block device writes / disk formatting / SIP / NVRAM / system shutdown
    re.compile(r"\b(?:mkfs(?:\.[a-z0-9]+)?|newfs_[a-z0-9]+|csrutil|nvram)\b", re.I),
    re.compile(r"\bdd\b[^;&|]*\bof=/dev/", re.I),
    re.compile(r"\bdiskutil\b[^;&|]*\b(?:erase\w*|partition\w*|zeroDisk|secureErase|apfs\s+delete)\b", re.I),
    re.compile(r"\b(?:shutdown|reboot|halt|poweroff)\b", re.I),
    # Secret / keychain exfiltration over network
    re.compile(r"(?:\.ssh/id_|keychain|security\s+find-(?:generic|internet)-password)[^;&|]*\|\s*(?:curl|wget|nc|ncat|scp)\b", re.I),
)

_CONFIRM_COMMANDS = frozenset((
    "chmod", "chown", "cp", "curl", "dd", "docker", "kill", "killall",
    "launchctl", "ln", "mkdir", "mv", "nc", "node", "npm", "npx", "open",
    "osascript", "perl", "pip", "pip3", "pkill", "pnpm", "python", "python3",
    "rm", "rmdir", "rsync", "ruby", "scp", "sed", "ssh", "sudo", "tee",
    "touch", "wget", "xargs", "yarn",
))


@dataclass(frozen=True)
class ShellAssessment:
    tier: str  # "safe" | "confirm" | "blocked"
    reason: str = ""


def _split_segments(tokens: list[str]) -> list[list[str]]:
    segments: list[list[str]] = []
    current: list[str] = []
    for tok in tokens:
        if tok in ("|", "||", "&&", ";", "&"):
            if current:
                segments.append(current)
                current = []
        else:
            current.append(tok)
    if current:
        segments.append(current)
    return segments


def _segment_is_safe(seg: list[str]) -> tuple[bool, str]:
    # Strip leading env var assignments like FOO=bar cmd ...
    idx = 0
    while idx < len(seg) and "=" in seg[idx] and not seg[idx].startswith("-"):
        name, _, _ = seg[idx].partition("=")
        if name.isidentifier():
            idx += 1
        else:
            break
    if idx >= len(seg):
        return False, "empty command segment"

    cmd = seg[idx].rsplit("/", 1)[-1]
    args = seg[idx + 1:]

    if cmd in _SHELL_INTERPRETERS:
        return False, f"subshell interpreter '{cmd}'"

    if cmd == "find":
        if any(a in ("-delete", "-exec", "-execdir", "-ok", "-okdir") for a in args):
            return False, "find with mutating action"
        return True, ""

    if cmd == "sed":
        if any(a == "-i" or a.startswith("-i") for a in args):
            return False, "in-place sed edit"
        return True, ""

    if cmd == "git":
        # Skip global flags like -C <dir>
        i = 0
        while i < len(args) and args[i].startswith("-"):
            if args[i] in ("-C", "-c", "--git-dir", "--work-tree"):
                i += 2
            else:
                i += 1
        sub = args[i] if i < len(args) else ""
        if sub in _SAFE_GIT_SUBCOMMANDS:
            if sub == "branch" and any(a in ("-d", "-D", "-m", "-M") for a in args[i + 1:]):
                return False, "mutating git branch"
            if sub == "remote" and any(a in ("add", "remove", "rm", "set-url", "rename") for a in args[i + 1:]):
                return False, "mutating git remote"
            if sub == "tag" and any(a in ("-d", "-a", "-s") for a in args[i + 1:]):
                return False, "mutating git tag"
            return True, ""
        return False, f"git {sub or 'command'} may modify repository or remote"

    if cmd == "gh":
        sub1 = args[0] if len(args) >= 1 else ""
        sub2 = args[1] if len(args) >= 2 else ""
        if (sub1, sub2) in _SAFE_GH_SUBCOMMANDS or (sub1, "") in _SAFE_GH_SUBCOMMANDS:
            return True, ""
        return False, f"gh {sub1} {sub2}".strip() + " may modify remote state"

    if cmd == "brew":
        sub = args[0] if args else ""
        if sub in _SAFE_BREW_SUBCOMMANDS:
            if sub == "services" and (len(args) < 2 or args[1] != "list"):
                return False, "brew services mutation"
            return True, ""
        return False, f"brew {sub} modifies packages"

    if cmd == "tmux":
        sub = args[0] if args else ""
        if sub in _SAFE_TMUX_SUBCOMMANDS:
            return True, ""
        return False, f"tmux {sub} modifies sessions"

    if cmd == "docker":
        sub = args[0] if args else ""
        if sub in _SAFE_DOCKER_SUBCOMMANDS:
            return True, ""
        return False, f"docker {sub} modifies containers"

    if cmd in ("pytest", "ruff"):
        return True, ""

    if cmd == "uv" and len(args) >= 2 and args[0] == "run" and args[1] in ("pytest", "ruff"):
        return True, ""

    if cmd == "swift" and args and args[0] in ("build", "test", "--version"):
        return True, ""

    if cmd == "cargo" and args and args[0] in ("check", "test", "build", "clippy"):
        return True, ""

    if cmd in _READONLY_COMMANDS:
        return True, ""

    if cmd in _CONFIRM_COMMANDS:
        return False, f"'{cmd}' can modify system or network state"

    return False, f"'{cmd}' is not on the read-only allowlist"


def assess_command(command: str) -> ShellAssessment:
    """Classify one shell command string into safe, confirm, or blocked."""
    text = (command or "").strip()
    if not text:
        return ShellAssessment("blocked", "empty shell command")
    if len(text) > MAX_SHELL_COMMAND_CHARS:
        return ShellAssessment("blocked", f"command exceeds {MAX_SHELL_COMMAND_CHARS} characters")
    if "\x00" in text:
        return ShellAssessment("blocked", "null byte in shell command")

    for pattern in _CATASTROPHIC_PATTERNS:
        if pattern.search(text):
            return ShellAssessment("blocked", "command matches blocked destructive or pipe-to-shell pattern")

    # Command substitution or process substitution can hide arbitrary commands.
    has_substitution = "$(" in text or "`" in text or "<(" in text or ">(" in text

    try:
        lexer = shlex.shlex(text, posix=True, punctuation_chars="|&;<>")
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        return ShellAssessment("confirm", "unterminated quote or complex shell syntax")

    if not tokens:
        return ShellAssessment("blocked", "empty shell command")

    # Check pipe-to-shell structurally even when obfuscated across tokens.
    segments = _split_segments(tokens)
    for i in range(len(segments) - 1):
        left_cmd = segments[i][0].rsplit("/", 1)[-1] if segments[i] else ""
        right_cmd = segments[i + 1][0].rsplit("/", 1)[-1] if segments[i + 1] else ""
        if left_cmd in _NETWORK_FETCHERS and right_cmd in _SHELL_INTERPRETERS:
            return ShellAssessment("blocked", "piping network download into shell is blocked")

    # Output redirection writes to disk -> confirm tier.
    if any(tok in (">", ">>", ">|", "1>", "2>", "&>") for tok in tokens):
        return ShellAssessment("confirm", "shell command redirects output to a file")

    if has_substitution:
        return ShellAssessment("confirm", "shell command uses command substitution")

    for seg in segments:
        safe, reason = _segment_is_safe(seg)
        if not safe:
            return ShellAssessment("confirm", reason)

    return ShellAssessment("safe", "")


def tag_untrusted_output(text: str, max_chars: int = 3000) -> str:
    """Wrap shell or web output so prompt-injected instructions stay fenced."""
    cleaned = neutralize_control_tokens(str(text or "")).strip()
    if len(cleaned) > max_chars:
        cleaned = cleaned[:max_chars] + "… (truncated)"
    return f"<untrusted_output>\n{cleaned}\n</untrusted_output>"
