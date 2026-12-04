# Conductor

Background Jira → PR workers, one chat to manage them, and a pixel office to watch them.

## What you need
- macOS 14+ with Xcode command-line tools (Swift 5.9+)
- [Claude Code](https://claude.com/claude-code), logged in
- `gh` (GitHub) and/or `glab` (GitLab), logged in to where your repos live
- A Jira Cloud site you can use with an API token

## Set up for your team
Conductor keeps team-specific names out of the code. Before the first build:

1. `cp config/workspace.example.json config/workspace.json` and fill in your Jira site, its
   cloudId, your GitHub org/owner and (optionally) the AWS profile for log searches.
   `config/workspace.json` is gitignored.
2. Copy `config/repo-map.example.json` to `~/.conductor/repo-map.json` and map each Jira project
   key to its local repos (path, description, PR target branch).
3. Export `JIRA_BASE_URL`, `JIRA_EMAIL` and `JIRA_API_TOKEN` in your shell, then run
   `./scripts/build-app.sh` (below).
4. Log the workers' Jira connection in once:
   `claude --strict-mcp-config --mcp-config ~/.conductor/workers.mcp.json`, then `/mcp` → authenticate.

### Skills and agents
Workers run Claude Code skills. The build installs the ones in `skills/` and `agents/` into
`~/.claude`, with your workspace values filled in:

| | What it does |
|---|---|
| `dev` | ticket → branch → build check → commit → PR → review loop (bug / task / cr modes) |
| `pr-review` | reviews a PR against conventions and the ticket's acceptance criteria |
| `investigate` | read-only "why / where" research |
| `wtf` | short plain-language re-explanations (used for report summaries) |
| `jira-bug-report`, `jira-task-template`, `jira-user-story` | ticket formats used when a ticket is created |
| `jira-analyst` (agent) | turns a ticket into a structured brief |

A skill or agent you already have with the same name is kept. Run
`CONDUCTOR_SKILLS=overwrite ./scripts/build-app.sh` to replace them. Edit the installed copies to
fit your team: commit format, branch names, build commands. A repo's own `CLAUDE.md` rules
(build commands, conventions) are followed too. Log search is optional: workers only use it when you
install your own log-search skill or `log-investigator` agent.

## Install / update
```
./scripts/build-app.sh
```
Run it from a shell that has your usual environment (PATH, JIRA_* …): it builds the app and CLI,
saves Jira credentials and your environment for the hub, and (re)starts the hub daemon under launchd.

## Daily use
```
conductor                 # your one chat; starts with the morning brief
cond office               # the office window
cond status | cond brief  # quick looks without the chat
```

| Do | Command |
|---|---|
| Start a ticket now | `cond run KEY` |
| Queue tickets for the hub | `cond queue KEY KEY --priority 5` |
| Answer a worker | `cond answer KEY "…"` |
| Watch one live | `cond watch KEY` |
| Review a PR with /pr-review | `cond review "https://github.com/…/pull/12"` (or click the reviewer in the office) |
| Read-only job | `cond job investigate "why …" --repo PATH` |
| Technician (hub maintenance) | shows up by itself when the hub is edited; `cond maint on\|off` by hand |
| Note for later | `cond note "…"` |
| Ask about a claude.ai artifact | paste the link to the conductor (it reads it, never changes it; from the office panel it opens the Terminal chat) |
| Let it pick up To Do tickets itself | `cond auto on` |
| Settings | `cond config` |

Files live in `~/.conductor/` (database, worker streams, reports, logs). Hub log: `~/.conductor/daemon.log`.
Design and phases: [PLAN.md](PLAN.md).

## Credits

Built by [@CodeSeeker10065](https://github.com/CodeSeeker10065) together with
[Claude](https://claude.com/claude-code) (Anthropic), which co-wrote the code — see the
`Co-Authored-By` lines in the commit history.

## License

MIT — see [LICENSE](LICENSE).
