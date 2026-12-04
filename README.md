# Conductor

Background Jira → PR workers, one chat to manage them, and a pixel office to watch them.

## Set up for your team
Conductor keeps team-specific names out of the code. Before the first build:

1. `cp config/workspace.example.json config/workspace.json` and fill in your Jira site, its
   cloudId, your GitHub org/owner and (optionally) the AWS profile for log searches.
   `config/workspace.json` is gitignored.
2. Copy `config/repo-map.example.json` to `~/.conductor/repo-map.json` and map each Jira project
   key to its local repos (path, description, PR target branch).
3. Workers run your Claude Code skills (`/dev`, `/pr-review`, `/investigate`, …), so those need to be
   installed in `~/.claude/skills`.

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
