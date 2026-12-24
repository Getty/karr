[![karr — a llama signalman at a lever frame, routing kanban cards across tracks](https://raw.githubusercontent.com/Getty/karr/main/assets/github.png)](https://github.com/Getty/karr)

# App::karr

A kanban board that lives inside your Git repository, built for work shared
between AI agents and people. `karr` is a command line tool: agents and humans
create, pick, move and hand off cards with it, and `karr-foundation` keeps
agents working across many boards unattended.

## Why Git-native

The board is stored in `refs/karr/*`, not in commits, branches or a checked-in
directory:

- no server and no second ticket system: the repository you already have is the
  board, and `git` transport syncs it
- cards never collide with code, never show up in a diff and never cause a
  merge conflict in the work tree
- several agents on several machines share one board: a claim says who works a
  card, and a write that changes the board fetches it first and pushes after
- a card is Markdown with YAML frontmatter, compatible with
  [kanban-md](https://github.com/antopolskiy/kanban-md)

## Quick start

Install (see [Install](#install) for binaries and Docker), then run inside a Git
repository:

```bash
karr init --name "My Project"
karr create "Fix login bug" --priority high --status todo
export KARR_CLAIM=$(karr agent-name)     # who you are, once per session
karr pick --move in-progress             # claim the best card from todo
karr board
karr handoff 1 --note "Ready for review" --timestamp --release
```

`handoff --release` puts the card in `review` without a claim, so the reviewer
claims it under their own name. Without `--status todo` a new card waits in
`backlog`, where nobody picks it until it is promoted with `karr move ID todo`.
In a repository with a remote, a fresh clone gets the board with `karr sync`.

## Features

**Board.** Columns, priorities, classes of service, tags, due dates, blocking,
dependencies (also across repositories), activity log and flow metrics.
`karr dashboard` shows every board below a directory at once.

**Claims for several agents.** `karr pick` claims the next card atomically, a
claim expires by itself, and another agent's live claim is refused.
[Working with agents](https://github.com/Getty/karr/blob/main/docs/multi-agent.md).

**Sync over Git refs.** Writing commands fetch and push the board; `karr sync`
does it on demand, and `karr backup` snapshots it as YAML.
[Storage and sync](https://github.com/Getty/karr/blob/main/docs/storage.md).

**Read-only clones.** A clone the remote denies write access to, such as a
public repository over `https://` without credentials, reads the board and
refuses to change it instead of piling up changes it cannot publish. See
`karr readonly`.

**Skills for agents.** `karr skill install` gives Claude Code, Codex or Cursor
the skills that teach them the board.

**karr-foundation.** A single-shot companion for cron or a timer: it looks at
many repositories, decides where there is work and runs your agent command
there, or just shows all boards. Agents run only where you opt in.
[karr-foundation](https://github.com/Getty/karr/blob/main/docs/foundation.md).

**Docker.** `raudssus/karr` runs the same CLI without a Perl install.

## Install

```bash
cpanm App::karr        # Perl 5.20 or newer, git 2.4 or newer
```

Standalone programs for Linux, macOS and Windows, which need no Perl, are
attached to each [GitHub release](https://github.com/Getty/karr/releases).
Download, checksums, platform notes and Windows from source:
[docs/install.md](https://github.com/Getty/karr/blob/main/docs/install.md).
Strawberry Perl 5.30 to 5.34 has limits, named there.

Shell completion for bash, zsh and fish:

```bash
source <(karr completion bash)     # zsh and fish: see docs/commands.md
```

## Docker

```bash
docker run --rm -it -w /work -v "$(pwd):/work" raudssus/karr:latest board
```

`latest` runs karr as the owner of the mounted directory, `user` as a fixed
`1000:1000`. For a remote over SSH and a ready-made shell alias:
[docs/docker.md](https://github.com/Getty/karr/blob/main/docs/docker.md).

## Commands

Every command has `--help`, and `perldoc karr` maps them to their manual pages.
Bare `karr` shows the board.

| Command | What it does |
|---|---|
| `init` | create the board in this repository |
| `create`, `show`, `list` | add a card, read it, filter and search |
| `edit`, `move` | change a card, or its column |
| `pick`, `handoff` | claim the next card, send it to review |
| `unlock` | show or break pick locks left by a dead agent |
| `archive`, `delete` | soft-delete, remove for good |
| `board`, `dashboard` | one board, or all boards below a directory |
| `log`, `metrics`, `context` | activity, flow figures, a summary for agent files |
| `needs` | dependencies on cards in other repositories |
| `config`, `disable`, `enable` | board settings, opt out of automated runs |
| `sync`, `readonly` | exchange the board, mark a clone read-only |
| `backup`, `restore`, `destroy` | snapshot, replace, remove the board |
| `materialize`, `import` | board to files and back (kanban-md) |
| `repair` | migrate data written by old karr versions |
| `skill`, `agent-name`, `completion` | agent skills, claim name, shell completion |
| `set-refs`, `get-refs` | share other payloads in Git refs |

## Documentation

- [Commands](https://github.com/Getty/karr/blob/main/docs/commands.md): ids, output formats, exit codes, completion
- [Working with agents](https://github.com/Getty/karr/blob/main/docs/multi-agent.md): claims, handoff, dependencies, skills
- [karr-foundation](https://github.com/Getty/karr/blob/main/docs/foundation.md): agents across many repositories
- [Storage and sync](https://github.com/Getty/karr/blob/main/docs/storage.md): refs, read-only clones, backup, helper refs
- [Install](https://github.com/Getty/karr/blob/main/docs/install.md) and [Docker](https://github.com/Getty/karr/blob/main/docs/docker.md)
- [Sandbox](https://github.com/Getty/karr/tree/main/ex): try a whole fleet on one machine without a server
- [Vocabulary](https://github.com/Getty/karr/blob/main/CONTEXT.md) and [decision records](https://github.com/Getty/karr/tree/main/docs/adr)
- [Perl modules](https://metacpan.org/pod/App::karr): `perldoc App::karr`

## License

This is free software, licensed under the Artistic License 2.0. See the
[LICENSE](https://github.com/Getty/karr/blob/main/LICENSE) file for the full
text.
