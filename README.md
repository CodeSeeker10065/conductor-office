# Conductor

Background Jira → PR workers, one chat to manage them, and a pixel office to watch them.

## What you need
- macOS 14+ with Xcode command-line tools (Swift 5.9+)
- [Claude Code](https://claude.com/claude-code), logged in
- `gh` (GitHub) and/or `glab` (GitLab), logged in to where your repos live
- A Jira Cloud site you can use with an API token
- Optional: [Vinyl 33⅓](https://github.com/CodeSeeker10065/vinyl33), the music player the office turntable plays along with (clicking the turntable opens that page if it isn't installed)

## Set up (new teammate)
1. Clone this repo, then run `./scripts/build-app.sh` from Terminal. It builds and installs the app and
   the `cond` CLI, starts the hub, and prints a checklist.
2. If anything on the checklist is missing, Conductor Office opens on its **Setup** window. Work down it:

   | Item | What you do |
   |---|---|
   | Claude Code | **Log in to Claude** opens Terminal on `claude auth login` |
   | GitHub / GitLab | **Log in** opens `gh auth login --web` (or `glab auth login`); one of them is enough |
   | Jira | Type your site, email and an [API token](https://id.atlassian.com/manage-profile/security/api-tokens). The site's cloudId is looked up for you |
   | Workers' Jira login | **Log in for workers** opens Claude Code; type `/mcp`, choose `jira`, then Authenticate (once) |
   | Your repos | **Find my repos** looks through your code folders and suggests which repo belongs to which Jira project, from the ticket keys in its branches and commits. Untick any wrong guesses, check the PR target branch, then Save. **Add a folder…** for anything it missed |
   | Skills | Already set to the bundled skills. **Change** lets you pick your own skill for each job (see below) |
   | Hub | Starts by itself; **Start the hub** if it stopped |

   Each item is checked again when you come back from Terminal. The same walkthrough runs in Terminal
   with `cond setup` (`cond setup --check` just prints the checklist).

Everything is saved on your Mac only, under `~/.conductor/`: Jira credentials in `jira.json` (readable only
by you), your repos in `repo-map.json`, and workspace values in `workspace.json`. To redo a part, use
**Change** / **Find more repos** in the Setup window, or `cond setup --jira` / `cond setup --repos`.

### Before rolling it out to a team
Copy `config/workspace.example.json` to `config/workspace.json` only if you want to pin the values (Jira site,
GitHub org, AWS profile) for everyone who builds from your checkout. Otherwise Setup fills them in: the Jira
site and cloudId from the Jira step, and the GitHub owner from the remotes of the repos you saved.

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

**Use your own skills.** Workers don't have to use the bundled ones: pick any skill you have
(in `~/.claude/skills` or from a plugin) for each job in **Setup → Skills**, or in Terminal:

```
cond skills                       # what each job uses now
cond skills --list                # every skill you have
cond skills dev ship-ticket       # ticket work runs /ship-ticket KEY
cond skills review my-pr-review   # PR reviews run /my-pr-review <link> [KEY] [--dry-run] [--jira]
cond skills investigate default   # back to the bundled one
```

| Job | Your skill gets | Default |
|---|---|---|
| `dev` | `/<skill> KEY`: a Jira ticket to take to a PR | `dev` |
| `review` | `/<skill> <PR link> [KEY] [--dry-run] [--jira]`; it posts one comment | `pr-review` |
| `investigate` | `/<skill> <question>`, read-only | `investigate` |
| `logs` | the log-search request; scripts in the skill's folder may run | `search-aws-logs` (optional) |

Conductor adds its own unattended rules on top (no questions mid-run, never merge, end with an
`AUTO-RESULT:` line), so any skill works without changes. Choices are saved in `~/.conductor/workspace.json`.

A bundled skill you already have with the same name is kept. Run
`CONDUCTOR_SKILLS=overwrite ./scripts/build-app.sh` to replace them. Edit the installed copies to
fit your team: commit format, branch names, build commands. A repo's own `CLAUDE.md` rules
(build commands, conventions) are followed too. Log search is optional: log jobs only work once you have a log-search skill and choose it
(`cond skills logs <name>`).

## Install / update
```
./scripts/build-app.sh
```
Run it from Terminal so it picks up your usual environment (PATH and friends): it builds the app and
CLI, saves that environment for the hub, (re)starts the hub daemon under launchd, and prints the setup
checklist. Your Jira connection, repos and skills you've edited are kept.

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
