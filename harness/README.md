# Harness: role agents in boxes

Six roles, each running in its own container, driven from the host over a **control
panel**: a directory of markdown documents (objectives, projects, tasks, knowledge) that
lives beside your repos. The runner reference is the [top-level README](../README.md).

| Role | Does | Tier → model | Effort |
| --- | --- | --- | --- |
| `project-manager` | Reconciles documents against live git/gh state, refines drafts, decides what to dispatch, reflects merges | `deep` → opus | `xhigh` |
| `architect` | Judges whether a solution is sound, before it is built and again on the PR. Verdict only; writes no product code | `deep` → opus | `xhigh` |
| `lead-dev` | Implements features and fixes in a product repo, opens a PR | `standard` → sonnet | `high` |
| `qa-reviewer` | Writes tests, reviews an open PR against the task's acceptance criteria | `deep` → opus | `xhigh` |
| `devops` | CI, deploys, images, infra, observability | `standard` → sonnet | `high` |
| `cataloguer` | Turns merged work into knowledge-base entries | `standard` → sonnet | `medium` |

Tiers map to model aliases in the panel's `instance.config.json` (`light` → haiku,
`standard` → sonnet, `deep` → opus, `apex` → fable; no role uses `apex` by default), so a
panel follows the latest model in each family without edits. `roleTiers` and `roleEffort`
move a role; `fallbackModel` adds `--fallback-model` to every box. Effort is omitted for
the `light` tier, which rejects the flag.

The roles, the document schema and the panel template ship in this repo
(`harness/roles/`, `harness/template/`). The document protocol is compatible with an
[ai-bridge](https://github.com/alteos-gmbh/claude-code-setup) instance (after `claude-box harness migrate-okf`): same frontmatter,
statuses and human gates, so an existing instance works as a panel unchanged.

## Commands

```sh
claude-box harness init [<dir>] [--org X] [--email Y] [--no-git] [--keep-roles]
                                                  # stamp or refresh a panel (default $CLAUDE_BOX_ROOT/_panel)
claude-box harness do  [<panel>] "<what you want>" [--repo <name>] [--max-rounds N] [--dry-run]
                                                  # draft → implement → review → merge, driven to completion
claude-box harness do  --resume [--project <slug>] [--passes N] [--dry-run]
                                                  # continue drafted work, no re-drafting
claude-box harness new [<panel>] "<what you want>" [--project <slug>] [--repo <name>]
                                                  # just draft the documents
claude-box harness answer [<panel>] [--project <slug>]   # answer the PM's blocking questions
claude-box harness done <task path | project path | slug> [--no-pr]   # close work out yourself
claude-box harness clean  [<panel>] [--project <slug>] [-y]   # discard attempts: worktrees, branches, tasks back to ready
claude-box harness delete [<panel>] --project <slug> | --task <path> | --objective <slug> [-y] [--dry-run] [--purge] [--delete-remote]
claude-box harness purge  [--days N | --all] [-y]   # delete logs, runs and box dirs (auto: older than 7 days each tick)
claude-box harness tick   [<panel>] [--dry-run]     # one PM tick, then dispatch
claude-box harness loop   [<panel>] [gap]           # tick, wait, sleep, repeat, under a lock
claude-box harness stack  [<panel>] [--project <slug>]   # link dependent PRs into a stack
claude-box harness stop   [<panel>]                 # stop the driver and its boxes
claude-box harness status [<panel>]                 # lock, autonomy, in-flight, last tick, queues
claude-box harness autonomy [gated|promote|full]    # who promotes and who merges
claude-box harness memory [<panel>] | --list | --accept <file> | --drop <file>
claude-box harness ui     [<panel>] [--port N] [--actions]   # dashboard, default port 7777
claude-box role <role> [--instance <dir>] [--task <path>] [--repo <name>] [--tier <tier>] [--prompt <text>] [--detach] [--dry-run]
```

`<panel>` resolves in this order: the argument, `$CLAUDE_BOX_PANEL`, the current
directory if it is a panel, the only panel under `$CLAUDE_BOX_ROOT`. With one panel you
never type its path. A panel is `instance.config.json` + `SCHEMA.md` + `.claude/agents`.

## Set up a panel

```sh
claude-box harness init --org <your-gh-org> --email you@example.com
```

That stamps `$CLAUDE_BOX_ROOT/_panel` as a local git repo (`--no-git` for a plain
directory). `init` is idempotent and keeps two things apart: it **refreshes the
machinery** (roles, `SCHEMA.md`) on every run so a fix reaches every panel, and **never
touches your data** (config, projects, objectives, knowledge, log). `--keep-roles` leaves
an edited role alone. Pass a directory to keep several panels; the harness then asks
which one instead of guessing.

The panel is not this repo on purpose: it holds your task queue and knowledge base,
which version at a different rate than the tool and which you may keep private or share
with a team.

| | What | Who maintains it |
| --- | --- | --- |
| `claude-box` | the tool: runner, roles, template, tests | this repo |
| `_panel` | your data: objectives, projects, tasks, knowledge | you; it is the work |
| a target repo | the product code the agents change | already yours |

A panel is an [OKF v0.3](https://github.com/open-knowledge-format/open-knowledge-format)
knowledge bundle, read and written through one strict reader, `harness/okf.py`. The rules the
harness holds you to:
- frontmatter is YAML 1.2;
- `status` is OKF lifecycle (`draft` | `stable` | `deprecated`), derived by the host, and the
  board column is `x-workflow`;
- `generated` records who made a document's content;
- `index.md` and `log.md` carry no frontmatter (only the bundle-root `index.md`, with
  `okf_version: "0.3"`);
- cross-links are bundle-relative.

An older panel, including an ai-bridge or loopd one, is refused until you run
`claude-box harness migrate-okf <panel>`. It backs up first, has a `--dry-run`, and is safe to
run twice.

## One request, driven to completion

```sh
claude-box harness do "add rate limiting to the quote endpoint"
```

The host drives the chain itself, because it launches every box and sees each one exit;
the only wait is CI, which gets a bounded poll (`CLAUDE_BOX_CI_TIMEOUT`, default 900 s).

```
project-manager drafts the documents
  → host promotes the refined drafts                  (autonomy: promote or full)
  → architect judges the design                       (only when the task says design_review: required)
  → the assigned role implements, in its own box
  → qa-reviewer reviews it
      ↳ changes requested? back to the implementer, up to --max-rounds (default 10, CLAUDE_BOX_QA_ROUNDS)
      ↳ qa blocked it, with a reason?  the run stops there: the block is not sent back
  → wait for CI, then the host merges                 (autonomy: full)
  → the project-manager drafts the follow-ups the roles listed (one box, only when any wait)
```

A drafted follow-up carries `follow_up_of: <source task>`. Autonomy promotes at most
`followUpsPerRun` of them per run (`instance.config.json`, default 2); the rest wait for a
later run, or for you. Other drafts are not held back by them.

It stops where a human is genuinely required:

| Exit | Why it stopped | What to do |
| --- | --- | --- |
| `2` | the PM raised an `open_question` that nothing downstream can answer | it offers to ask you there and then; otherwise `harness answer` |
| `3` | autonomy is `gated`, so promotion is yours | promote, or `harness autonomy promote` |
| `0` | the task reached `done` | nothing |

A task blocked with a reason waits for `--retry`, with two exceptions. `--resume` retries
it once every task it `depends_on` is qa-approved or done since it last ran. And the
dashboard's **work on it** button (with `--actions`) runs `harness do --task <it> --retry` in
the background for a blocked, ready or idle in-progress task.

`do` is for one request in the foreground: no polling, no idle ticks, no cost while
nothing happens. `loop` is a scheduler for a queue (several projects, CI finishing later,
questions answered tomorrow); every tick spends a project-manager box whether or not
anything changed, so run it over a backlog, not an idle panel.

### Creating work without running it

`harness new "<sentence>"` has the project-manager write the project and task documents:
it decides whether the work belongs in an existing project, splits it into independently
reviewable slices, fills `acceptance_criteria`, and raises `open_questions` where a
decision is yours. Everything it writes is `status: draft`; it cannot promote.
`--project <slug>` adds to an existing project, `--repo <name>` names the target. A
hand-written task at `projects/<slug>/tasks/<id>.md` with `status: draft` works too;
`SCHEMA.md` in the panel has the shape.

### Answering a blocking question

A numbered `open_questions` entry keeps a task unpromotable. `harness do` offers to ask
you on the spot; otherwise `harness answer` prompts for each open question and appends
the answer to its line (`"Q1: which region? --- eu-central-1"`), which the
project-manager folds in and clears on its next pass.

### Resuming

```sh
claude-box harness do --resume                     # everything unfinished
claude-box harness do --resume --project <slug>    # just that project
claude-box harness do --resume --dry-run           # what it would pick up
```

Resume never drafts, so it cannot duplicate a project. It first runs one project-manager
box to fold your answers into the tasks, clear the entries, and cancel any task whose
answer said to skip it. Then it takes `ready`, `in-progress` and `in-review` tasks, skips
`done`, `cancelled` and `blocked`, continues an `in-progress` task from its `# Result`
rather than restarting it, and makes another pass whenever something in scope becomes
actionable again, up to `--passes` (default 3).

### Closing work out yourself

```sh
claude-box harness done projects/<slug>/tasks/t1.md          # a task, from any state
claude-box harness done projects/<slug>/project.md           # a whole project
claude-box harness done <slug>                               # same project, by slug
claude-box harness done projects/<slug>/tasks/t1.md --no-pr  # do not ask gh
```

Nothing in the harness writes `done` on its own; even `autonomy full`, which merges,
leaves the status alone. `done` records what was true: every URL in the task's `pr:` is
looked up with `gh` and the answer goes into `# Notes` verbatim, one of
`4 PR(s) merged, checked against gh`, `NOT every PR was merged — <url> OPEN`, or
`no PR on this task`. `done` is terminal; `harness clean` keeps it. The dashboard's
**mark done** button runs this command.

## Lifecycle rules

### Verdicts

`qa:` has two values, because CI is the source of truth:

| `qa:` | Meaning | Next |
| --- | --- | --- |
| `approved` | every criterion met, with a CI run as the evidence | merge (the host does it under autonomy `full`) |
| `changes-requested` | a defect against the criteria, or a criterion no CI job proves yet | another implementation round |

There is no verdict that hands verification to a person. A criterion a box cannot check
(a deployed environment, a secret, a browser) is a CI job that does not exist yet;
writing it is work, so it comes back as `changes-requested` with the job named. A job
that needs a secret nobody has granted is still written, referencing the name it should
have, and that name is listed under `## Blocked on` in the PR body.

### The design gate

A task with `design_review: required` is not implemented until the `architect` has
written `arch: sound`. On `arch: changes-requested` it goes back to `draft` for the
project-manager to rework. The project-manager requires a review when the work sets a
precedent (a new service or package, a schema or public API change, work crossing a repo
boundary, a migration, a new dependency, a pattern the codebase lacks) and not for a bug
fix or a change that follows an existing pattern. The architect is told to say when
things are fine; a reviewer that always finds problems gets ignored.

### Rounds live in the task document

The implementer reads the task document before every round: the qa-reviewer's findings
go in `# Review`, the architect's in `# Design review`, never as PR comments and never
through `gh pr review`, whose `--request-changes` and `--approve` notify people and change
the merge state. The PR has two agent-written surfaces: the body, rewritten in place each
round, and one comment, posted once the change is finished, naming what proves each
criterion.

### Review comments on the pull request

`qa: approved` is not the last word. Review bots and people comment on the PR afterwards, so
the host keeps going:

- It asks each bot in `reviewBots` (in `instance.config.json`, default
  `["alteos-dave-ai"]`) with a PR comment, `@<bot> review`, once per head of a ready PR.
  CodeRabbit needs no asking; it reviews a PR once it is ready.
- `harness do` waits for the bots (`CLAUDE_BOX_REVIEW_TIMEOUT`). A tick does not wait.
- The agents and you post as the same GitHub login. Every reply an agent posts ends with
  `— <login>-<agent> <!-- claude-box:agent -->`, for example `— ramalteos-dev`, `-qa` or `-pm`.
  A comment from that login without the marker is treated as yours.
- A finding is one of three things:
  - an unresolved, non-outdated thread that no agent has answered since a person last
    spoke in it (you count as a person);
  - a person's review, on any commit, that requests changes or lists points (a plain
    approval does not), or a bot's `CHANGES_REQUESTED` review of the head;
  - an alteos-dave-ai review of the head that reports bugs or misaligned points.

  A review's points count as answered only by a later PR comment from the login: your own
  answers any review before it; an agent's (other than qa's) answers a review only when it
  names the review's link. A qa verdict or a command to a bot (`@coderabbitai full review`)
  is not an answer. A person's later approval or change request settles their earlier reviews.
- A bot's follow-up after an agent's reply does not reopen a thread. That covers
  CodeRabbit's "Understood, I'll leave this for human review" and its learnings. Your reply
  or another person's does reopen it.
- alteos-dave-ai approves nothing while a thread is unresolved ("Not approved: 1 review
  threads are still unresolved"). When its latest review of the head says so, every open
  thread an agent already answered (or that is outdated) goes to the implementer once, as
  `open thread <id>`. The implementer resolves what its reply settled and leaves what waits
  on you. qa's approval stands, since resolving a thread changes no code. A thread still
  open after that is yours: the run prints its link and stops asking the bot. Once nothing
  is open, the bot gets one more ask, even past the per-head cap.
- Any finding withdraws the qa approval and goes to the implementer.
  - **Valid:** the implementer fixes it, replies `Fixed in <sha>: …` and resolves the
    thread.
  - **Not valid:** it replies with the evidence and resolves the thread itself.
  - **A question only you can answer** (product scope, a policy) stays open. Nothing waits
    on it.
- `harness do` keeps going until the head is approved by every bot or by a human: findings
  go to the implementer, qa reviews the fix, and the bots are asked about the new head.
  - A bot that answered without approving, or did not answer within
    `CLAUDE_BOX_REVIEW_TIMEOUT`, is asked again, at most `CLAUDE_BOX_REVIEW_ASKS` times per
    head.
  - A draft PR is marked ready once CI lets it through, and the run waits for that.
  - Review-bot rounds have their own budget, `CLAUDE_BOX_REVIEW_ROUNDS`, apart from the qa
    rounds of `--max-rounds`.
- A bot that answers "I could not finish the review because I reached my usage limit"
  is not asked again until the reset it names (five hours when it names none). The run
  waits for the reset (at most `CLAUDE_BOX_REVIEW_LIMIT_WAIT`) and then asks again. A human
  approval of the PR ends the wait at once.
- `autonomy full` merges only when every bot's latest review of the head is APPROVED, or a
  human approved it.

Past the cap, press **review again** on the task in the dashboard. It runs
`claude-box harness do --task <path> --review`, which asks the bots again and sends what
they find to the implementer.

### Announcing a reviewed PR in Slack

Once qa approved a PR's head and every bot in `reviewBots` approved that head, or is at its
usage limit, the host posts the PR for human review in the Slack channel named by
`slack.channel` in `instance.config.json` (a channel id: `{"slack": {"channel": "CD2J5C2Q6"}}`).
With no channel set, nothing is posted. In `full` autonomy nothing is posted either, because
the host merges.

- The post is one line: `<PR title> — <task description>. [github.com/<org>/<repo>/pull/N](<url>)`.
  A stacked PR adds `(on top of #M)`. A bot at its limit adds
  `(<bot> at its usage limit: qa agent review only)`.
- Each PR is announced once, ever. `harness do`, a tick and the usage-limit wait all check,
  and a record in the host state (`announced/<org>-<repo>-<N>`) stops any second post.
- It posts as you, through one headless `claude -p --model haiku` call allowed only the Slack
  send tool: the claude.ai Slack connector, or the Slack plugin when that is what loads.
  The call is stopped after `CLAUDE_BOX_ANNOUNCE_TIMEOUT` (180 s). `CLAUDE_BOX_HOST_CLAUDE`
  names the binary.
- A call that sent nothing (Slack refused, no login) is tried again at the next check. A send
  whose answer never came is not repeated: check the channel yourself.
- The task's notes carry the message link, and so does the PR row on the dashboard.

### Risk labels

The implementer sets `risk: low | medium | high` on the task by the worst thing the change
touches. The qa-reviewer corrects it when it is wrong. The host labels the task's PRs
`risk:<level>`, removes the other levels, and creates the labels in a repo on first use. It
applies each level to a PR once, so a later relabel by a human or alteos-dave-ai stands
until the task's own level changes.

### Reading CI

- Skipped is not failed. In a monorepo most jobs are path-filtered; a PR is judged by
  whether a check that ran failed, and by `mergeStateStatus`.
- Every failing check counts, required or not. `mergeStateStatus` is extra context,
  never the gate.
- A red check is not automatically the PR's fault. For every failing check the dashboard
  asks whether the same check already fails on the base branch and splits *caused by this
  change* (the task is marked stalled with the check names) from *already failing on
  `<base>`*. Roles are told the same: never make a check green by skipping a test,
  loosening an assertion or disabling the job; reproduce a failure locally before
  guessing; "it's flaky" needs two runs' evidence.

### Objectives and the cataloguer

Every project gets `objectives/<slug>.md`: the goal in one line, **Why now**, **Done when**
(two to four checkable statements), **Not doing**; the project document points at it with
`objective:`, and `status: met` cites what proves each line. Once `qa: approved` is on a
task, the host dispatches one cataloguer box, stamps `catalogued:` on the document so it
never happens twice, and lets it write into `knowledge/`: a Finding, a Service page, or a
Runbook. None is fine when the task taught nothing durable.

## How a tick works

A tick runs the project-manager in a box, reads the dispatch intents it wrote, validates
each, launches a box per accepted intent, waits, and checks that nobody promoted a task.

### Intents, not the engine socket

A role box cannot launch containers. It writes `.harness/intents/<name>.json`; the host
launches the box. Mounting the engine socket into a box would hand a sandboxed agent the
host daemon. Every dispatch therefore exists as a file before a container does, so a tick
is replayable and a bad dispatch is inspectable, and the host can refuse one: the role
must be listed in `instance.config.json`, the task path must stay inside the panel, the
task's frontmatter must say `ready`, the target repo must be a git repo under the root,
no box may already own the task, and both caps must have room. Refusals land in
`.harness/intents/rejected/` with the reason. `maxAgentsInFlight` is intersected with
what the host can afford (memory budget ÷ per-box memory); the smaller number wins.

### Autonomy

```sh
claude-box harness autonomy            # current mode
claude-box harness autonomy promote    # the host promotes refined drafts
claude-box harness autonomy full       # the host merges too
claude-box harness autonomy gated      # take both back
```

| Mode | Promotion | Merge |
| --- | --- | --- |
| `gated` (default) | you | you |
| `promote` | the host, once a task has criteria and no open questions | you |
| `full` | the host | the host, if every machine gate passes |

The switch lives in the runner's state directory on the host, not in the panel, so an
agent cannot grant itself autonomy by editing a file. Promotion is never done by a role
in any mode: the host snapshots task statuses around every box and **reverts** any
`draft → ready` a role wrote, recording it in the tick's `violations.tsv`; it does the same
for a `qa:` verdict written by anything but that task's qa-reviewer box and an `arch:` by
anything but its architect. The image's policy denies `gh pr merge` outright. Every machine
gate on a `full` merge is required: `qa: approved` from the qa-reviewer box dispatched for
the task; the PR's head the one that box was given (recorded in host state when it starts,
so a push since withdraws the approval); the PR open and mergeable; at least one CI check
passed and none failed or is still running, so a PR with no checks or only skipped ones is
refused; at most `CLAUDE_BOX_MAX_MERGES_PER_TICK` (default 3) merges per tick. No gate covers whether the
task was specified correctly; everything is recoverable through git, which is not the
same as prevented.

### The lock

The lock is a directory in the state dir holding the driver's pid: a second loop against
the same panel cannot start, and a dead holder's lock is reclaimed. `harness stop` stops
the driver and its boxes.

## Memory

| Tier | Lives in | Scope | How it grows |
| --- | --- | --- | --- |
| Global | `<state>/harness/memory/` | every repo and panel | you accept a proposal |
| Panel knowledge base | `<panel>/knowledge/` | this panel's services, findings, runbooks | the `cataloguer`, directly |
| Repo-scoped | `<panel>/memory/repos/<repo>/` | one product repo | you accept a proposal |

Every role box gets all three read-only, later tiers overriding earlier ones, capped at
`CLAUDE_BOX_MEMORY_MAX` characters (default 8000). The knowledge base is referenced, not
inlined: its `index.md` is the lookup surface. A product repo that ships its own
`.harness/memory/` is read too, never written.

Role boxes never write memory. They propose into `<panel>/.harness/pending/`:

```markdown
---
tier: global | repo
repo: <repo-name>          # required when tier is repo
evidence: <task path, PR link or file:line>
---

One or two sentences, phrased as an instruction to a future agent.
```

`harness memory` reviews the queue (`[a]ccept [e]dit [d]rop [s]kip [q]uit`); an accepted
`repo` proposal lands in `<panel>/memory/repos/<repo>/`, never in the product checkout.
Commit the panel to share learnings with a team. The knowledge base is deliberately
outside this gate: the cataloguer writes it directly, because an index that lags behind
merged work is worse than no index.

## Watching boxes

Headless boxes run with `--output-format stream-json --verbose`, because the default text
output prints nothing until the run finishes. `harness/render-log.py` renders the stream:

```
·   session started
    thinking…
→   Bash  pnpm --filter configuration-studio-v2 exec playwright install
    ok
→   Write  apps/configuration-studio-v2/playwright.config.ts
»   Scaffolded the config and the login page object; running the suite now
✓   finished: success in 512.4s, 34 turn(s), $2.9104
```

```sh
claude-box logs -f <box>          # rendered, follows
claude-box logs --raw <box>       # the underlying stream-json
```

A box silent for `CLAUDE_BOX_STALL_TIMEOUT` seconds (default 420) counts as stuck; a box
older than `CLAUDE_BOX_ROLE_TIMEOUT` (default 2700) is stopped, and a task that times out
`CLAUDE_BOX_TASK_ATTEMPTS` times (default 3) blocks.

### Dashboard

```sh
claude-box harness ui --port 7777      # http://127.0.0.1:7777
claude-box harness ui --actions        # the page may also act, with a token minted per start
```

- **Waiting on you**: every unanswered question, first.
- **Projects**: title, repo, task counts by state, how many are waiting.
- **Board**: tasks by status; a task opens as a rendered plan (criteria, questions with
  answers, PR links with CI state, dependencies, the document as markdown with a raw
  toggle). Documents are agent-written and the page holds an action token, so everything
  is escaped and no document markup is ever inserted; there is a test for that.
- **Boxes in flight**: role, task, elapsed, newest action, running token estimate, live
  log tail. **Logs**: every recent box, running or finished.
- **Roles**: what each is for, model and effort, whether it is working now, runs,
  failures, total and average cost and time.
- **work on it** on a blocked, ready or idle in-progress task (with `--actions`): starts
  `harness do --task <it> --retry` in the background, unless a run or box already has it.
- **Memory**: what is in each tier, readable in full; proposals with **accept** and
  **drop** when actions are enabled, routed through `harness memory`.
- Refused dispatches with reasons; run history badging any reverted promotion.

It polls a read-only JSON endpoint over the same files the harness writes, bound to
`127.0.0.1` with no external assets. Token-shaped strings are redacted before any log or
proposal is served.

It asks GitHub about an open PR at most once a minute, about a merged one once, and not at
all while its tab is hidden; a rate-limit answer pauses every PR fetch for five minutes.
With `--actions`, a task whose pull requests have all merged is marked done the moment the
page sees it, with a note listing the PRs, instead of waiting for the next harness run.

## What a role box can reach

A box gets its own `~/.claude`, seeded from the sandbox config, not your host `~/.claude`.
Plugins, commands and skills are not seeded by default: process frameworks add planning
gates a headless box cannot answer and write plan documents into whatever repo they run in
(`CLAUDE_BOX_SEED_PLUGINS=host` copies the host's enabled plugins into each box;
`=1` seeds the sandbox config's own). Stacked PRs need no skill: `gh-stack` is in the image and the
workflow is in the roles. The image's hooks (secret scanning, scratch paths, no direct
push to a protected branch) apply to every box; see the
[runner README](../README.md#git-hooks-baked-into-the-image).

### Code standards every role reads

`harness/standards.md` goes into every role's system prompt: single responsibility, DRY
with the rule of three, KISS, current practice for types at the edges, error context,
bounded async, immutability, tests as specification, reversible migrations,
observability, security, accessibility, measured performance, and PR hygiene. A panel
that puts `STANDARDS.md` at its root replaces the shipped one.

### Installs

Roles use the box's shared pnpm store (warm between runs, hardlinked into
`node_modules`), never `--store-dir`, install the narrowest scope (`--filter <app>...`),
and never reset `pnpm-lock.yaml` to reinstall from scratch.

## Jira

Work is mirrored into Jira when the panel asks for it. No credential is forwarded: the
account's Atlassian connector is available inside every box (`claude mcp list` shows it
connected), so boxes read and write Jira with your access.

```json
"jira": {
  "enabled": true,
  "site": "your-org.atlassian.net",
  "project": "DPT",
  "epicIssueType": "Epic", "storyIssueType": "Story", "subtaskIssueType": "Subtask",
  "labels": ["agent"]
}
```

| Panel | Jira |
| --- | --- |
| project | Epic, key recorded in `jira_epic:` on `project.md` |
| task | Story, key recorded in `jira:` on the task |
| separable steps inside a task | Sub-tasks, only where genuinely separable |

One direction: the panel drives Jira. The project-manager creates the epic and stories,
copies the acceptance criteria in full into each ticket, records the keys, searches for
an existing issue before creating one, and reconciles drift every tick. The role doing
the work keeps its own issue honest (In Progress, In Review with the PR link, a comment
when it blocks), reads the available transitions rather than guessing, and never closes
an issue or opens a second one. The dashboard links each task and project to Jira. Only
the plumbing is testable without a real Jira; probe it with one cheap run first.

**Closing.** The host closes what is finished. When a task is `done` (its pull requests merged,
the project-manager's tick, or `harness done`), its story goes to Done and the task records
`jira_closed:`. The story's epic goes to Done only when a Jira search finds no issue under it
that is not Done, issues created outside the panel included. The projects carrying that epic
then record `jira_epic_closed:`, and each one whose tasks are all done or cancelled goes to
`done`. This runs at the start of `harness do --resume`, right after a merge moves a task to
done, and after the project-manager's tick. It is one `claude -p` run on the host per pass, on
Haiku, with no built-in tools and only the connector's issue, transition, search and site
tools. It needs your Claude Code logged in with the Atlassian connector. Your settings load,
since the connector comes with them, so the CLI is first started and stopped at its start-up
line (about 2 s, no model call) to list your other MCP servers, and the run leaves them out:
with every server loaded a run cost about $0.31, with only the connector about $0.003. The
connector's other tools are denied too, and a hook refuses any transition of a key outside the
pass's batch, or one that writes any field but Resolution Done (which a workflow such as
DPT's `Closed` requires): the prompt asks for transitions only, the hook makes sure. The story moves to a status named Done, or to the one Done-category status when
there is exactly one, never to Won't Do, Rejected or the like; anything else fails with the
transitions it saw. A pass carries at most eight stories (`CLAUDE_BOX_JIRA_BATCH`); the rest
go next pass. A connector that only offers to sign in counts as missing: sign in again with
`/mcp` in Claude Code on the Mac. `jira:` may hold the key in any case or a Jira `/browse/`
link; a value that names no single key gets one note asking for one. One pass runs at a time
per panel (a lock in the panel's state, taken over when its holder has died), and three failed
runs in a row pause it for an hour. An epic that cannot be checked three times asks for a human
on its project, once. A story that cannot be
closed is retried up to three times (`jira_close_tries:`), then its note asks you to close it
by hand. A run that fails (no `claude`, a timeout, no readable report) is retried next pass
without spending a try. The connector's tool prefix is `jira.connector`, default
`claude_ai_Atlassian_Rovo`. The connector runs on Atlassian's deprecated v1 endpoint, which
ends 2027-03-01, and re-adding the connector may change that prefix.

## Knobs

| Env var | Default | What it does |
| --- | --- | --- |
| `CLAUDE_BOX_PANEL` | | the panel, when not given as an argument |
| `CLAUDE_BOX_HOST_CLAUDE` | `claude` | the Claude CLI the host closes Jira issues with |
| `CLAUDE_BOX_JIRA_MODEL` | `haiku` | its model |
| `CLAUDE_BOX_JIRA_TIMEOUT` | `300` | seconds before that run is given up and retried next pass |
| `CLAUDE_BOX_JIRA_MAX_TRIES` | `3` | tries per story or epic before a human is asked |
| `CLAUDE_BOX_JIRA_BATCH` | `8` | stories per Jira pass |
| `CLAUDE_BOX_ROLE_TIMEOUT` | `2700` | seconds before a wedged box is stopped |
| `CLAUDE_BOX_STALL_TIMEOUT` | `420` | seconds of silence before a box counts as stuck; `0` disables |
| `CLAUDE_BOX_TASK_ATTEMPTS` | `3` | timeouts before a task blocks |
| `CLAUDE_BOX_QA_ROUNDS` | `10` | review rounds per `do` run (`--max-rounds`) |
| `CLAUDE_BOX_CI_TIMEOUT` | `900` | seconds `do` waits on CI before handing off |
| `CLAUDE_BOX_REVIEW_TIMEOUT` | `900` | seconds `do` waits for the review bots; an ask unanswered this long is repeated |
| `CLAUDE_BOX_REVIEW_POLL` | `30` | seconds between looks while waiting for them |
| `CLAUDE_BOX_REVIEW_ASKS` | `3` | asks per bot per head before a human presses **review again** |
| `CLAUDE_BOX_REVIEW_ROUNDS` | `10` | rounds of review-bot findings one `do` sends back, apart from `--max-rounds` |
| `CLAUDE_BOX_REVIEW_LIMIT_WAIT` | `21600` | seconds `do` waits for a bot's usage limit to reset |
| `CLAUDE_BOX_MAX_MERGES_PER_TICK` | `3` | ceiling on autonomous merges per tick |
| `CLAUDE_BOX_AUTOREBASE` | `1` | rebase a behind PR branch with `--force-with-lease`, never over uncommitted changes |
| `CLAUDE_BOX_MEMORY_MAX` | `8000` | character cap on the memory preamble |
| `CLAUDE_BOX_BOX_GRACE` | `45` | seconds a fresh dispatch counts as running before its box appears |
| `CLAUDE_BOX_HISTORY_DAYS` | `7` | runs, logs and box dirs older than this are purged each tick |
| `CLAUDE_BOX_MAX_REPOS` | `80` | repos under the root listed in every role's prompt |
| `CLAUDE_BOX_GH` | `gh` | the `gh` binary |
| `CLAUDE_BOX_TTY` | `/dev/tty` | where interactive prompts read from (tests point it at a file) |

Runner-wide knobs (`CLAUDE_BOX_ROOT`, `CLAUDE_BOX_STATE`, sizing, plugins) are in the
[runner README](../README.md#environment-variables).

## Tests

```sh
tests/run-all.sh
```

Covers `harness init` (machinery refreshes, your data never does), intent validation
including ai-bridge's `<org>/<repo>` spelling, caps and idempotency, memory tiering and
acceptance routing, lock contention and stale reclaim, prompt assembly, a whole tick, the
promotion guard, `do`, `answer`, `done`, `delete`, the dashboard page and actions, the
commit and push guards, the updater and the headless seam, all against
`CLAUDE_BOX_ENGINE=fake`.
