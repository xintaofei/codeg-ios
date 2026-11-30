# Changelog

All notable changes to Codeg for iOS are recorded here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Add changes under `## [Unreleased]` as you land them. When you cut a release,
`scripts/release.sh` moves that section under a new version heading and reuses
the text as the git tag message and the GitHub Release notes.

## [Unreleased]

### Added

### Changed

### Fixed

## [1.2.0] - 2026-11-30

### Added

- **Server version check** — the app reads each server's version and, on a
  server older than codeg 0.46, shows a standing notice to upgrade it;
  features that depend on a newer server stay off until the version is
  confirmed. Settings and About say when the version can't be read, with
  the reason and a retry.
- **Live MCP and skills lists** — Settings › MCP and Skills update when the
  servers or skills change on the desktop or another client, and re-check
  every 30 s while the app can't reach the server's event stream.
- **Provider templates and model fetching** — on codeg 0.50.1 a new model
  provider can start from one of the desktop's 15 vendor templates (its
  endpoints filled in, with a link to the vendor's key page), and "Fetch
  models" lists the provider's models — on an edit with the saved key, no
  retyping, at the provider's saved address only (the older editor gets
  the same). The list shows each provider's template and the agents using
  it, and filters by message format; an agent's model fields suggest the
  bound provider's models.
- **Claude Code cache mode** — switches for a 1-hour prompt cache for the
  main agent and for subagents.
- **Codex under-development warning switch** — on codeg 0.49 and later,
  hide codex's "Under-development features enabled" notice.
- **Reasoning-effort ranges** — on codeg 0.48 and later the model list
  shows each model's reasoning-effort range when the agent names it.
- **Antigravity settings** — on codeg 0.50 and later, Antigravity's page
  sets its authentication method and credentials, Turbo, the terminal
  sandbox and telemetry, and signs in without a browser on the server: get
  a sign-in link, approve it on the phone, paste the code back. Sign out to
  switch accounts. On codeg 0.50.1 its models can come from a model
  provider's OpenAI Chat or Gemini endpoint, with the levels each model
  offers in the reasoning-level picker.
- **DeepSeek settings** — DeepSeek's page sets its endpoint and API key,
  or on codeg 0.50.1 a model provider's Anthropic Messages endpoint; on
  codeg 0.47 and later with deepseek-acp 0.10 or later it also edits the
  other providers a DeepSeek session can switch models to.
- **System agent installs** — for agents codeg runs from the server's own
  install (Antigravity's `agy`, Kiro CLI, …) the Version card says whether
  it was found on the server and where to get it, and upgrades it through
  its own updater with the updater's output shown live.

- **Edit and resend a message** — long-press one of your messages and pick
  "Edit message" to change it and send it again: the conversation goes back
  to just before it, and everything after it is replaced by the new reply.
  Offered only while the conversation's agent is connected and says it can
  (codeg 0.49 with claude-agent-acp 0.112 or codex-acp 2.12 and later) —
  never on an older server, which would send the edit as a new message.
  Not offered for the first message; a message whose images weren't saved
  says why it can't be edited instead of dropping them.
- **Ask about this** — on codeg 0.49 and later, the Ask button under a reply
  (or "Ask about this" in a message's long-press menu) opens the message to
  pick the passage to ask about, then starts a side conversation with it
  quoted and linked to this one, on the agent of your choice. Session
  Details lists a conversation's ask conversations, and an ask conversation
  can be converted to a normal one from its "…" menu. A link to a
  conversation in a transcript (`codeg://session/<id>`) opens it.
- **Waiting for you** — while the agent waits on a permission, an answer or
  a plan approval, the session's title bar says so, and so does its row in
  a list shown beside it (iPad).
- **To-do board** — the desktop's to-dos, under Activity's new
  Sessions | To-dos switch (with how many need you), a project's To-dos tab
  and an iPad sidebar row: To do / In progress / Needs you / Done (paged on
  a phone, side by side on iPad), searchable and filtered by project, update
  time, canceled and archived, kept live from the server's task events and
  a 30 s / 60 s check. A to-do's page shows its progress, problem, result,
  changed files with their diff, timeline and details, and opens its
  conversation, which says the to-do drives it; `codeg://task/<id>` opens
  it. New, edit (only the fields you changed; the agent choice left as the
  desktop has it on codeg 0.48+), delete, reorder a project's to-dos,
  schedule, apply a template, start and cancel — each checked against the
  to-do as it is now, and stopped with "This to-do changed elsewhere" when
  it moved.
- **To-do board: run, accept and deliver** — retry with a note, requeue
  (continuing the canceled session by default on codeg 0.50.1), follow up
  with one of four intents, stop waiting for background work, merge (into
  the project's merge queue when another merge is running), leave the
  queue, complete, put aside and back, archive, start all and archive all,
  and delete a worktree or retry its cleanup — from a card's swipe, its
  long-press menu or the to-do's page, notes and follow-ups with images.
  A reviewed to-do can be delivered as a pull (merge) request — pushed back
  onto a pull request's branch, opened with its title, draft flag, the
  issues it closes and a commit of what the worktree left uncommitted (every
  file listed), or updating the one it opened — with the issue's thread
  comment stored first. Every action re-reads the to-do and stops, showing
  what changed, when the desktop moved it, queued its merge, archived it,
  recorded a pull request or changed the comment in the meantime.
- **To-do settings, templates and sources** — a project's (or the global)
  task settings: follow the global defaults or keep its own, the default
  agent, auto-processing and its concurrency, compaction, merge strategy,
  auto-merge, the worktree default, location and commands, and per-stage
  instructions, saved with only the keys changed here. Save the editor's
  to-do as a template or delete one; edit a description's images; create a
  to-do from a project's GitHub, GitLab or Gitea issue or pull request, or
  from a chat message's long-press menu or a reply's footer.

### Changed

- **Needs codeg 0.46 or later** — this release fixes compatibility with
  codeg 0.46 and later, including 0.50.1. On a server older than 0.46 the
  app shows a standing notice to upgrade it, and the features that depend
  on a newer server stay off.
- **Runs on iOS 18 and later** — the minimum system drops from iOS 26 to
  iOS 18. iOS 26 keeps Liquid Glass; earlier systems draw flat surfaces and
  the standard bordered buttons in its place.
- **MCP on the server's MCP engine** — Settings › MCP now lists every
  agent's servers as each agent has them, without merging: definitions
  that differ between agents are shown apart, secrets are masked until
  shown, and each agent has its own switch. Add a server as JSON or by
  pasting a configuration, edit a definition, rename or remove a server:
  every change shows what each agent's file would get before it's saved,
  is checked again if a file changed meanwhile, and the result says per
  agent what was written — and, for a save that failed part-way, where the
  copy from before is. A change made elsewhere to a server you're editing
  stops the save until you choose to keep your version, and MCP keeps
  working behind a proxy that blocks the server's version check.
- **Each conversation keeps its own options** — on codeg 0.48 and later,
  opening a conversation restores that conversation's own model, mode and
  options, and a choice made in it no longer becomes the default for new
  sessions. Its options sheet doesn't start the agent just to show them:
  until the conversation is connected it says it keeps its last settings.

### Fixed

- **Why an agent's switch didn't flip** — the Agents list now says why the
  server refused an enable switch, and when the cause is a model-provider
  format the provider no longer serves, points to the agent's page, where
  saving switches it to one the provider does serve.
- **Deleting a provider that's in use** — the app checks the provider as
  the server has it now and names the agents still using it instead of
  sending the delete; an endpoint change that would leave a bound agent
  with no format it can use is flagged before saving.
- **Antigravity's mode and mode option agree** — picking a mode, or the
  mode option, shows on the other one right away.
- **Model providers on codeg 0.50.1** — the Model Providers page reads the
  new provider shape (one base URL per message format) as well as the old
  one, and adds and edits providers in whichever shape the server speaks:
  name, API key, endpoints and model IDs. An agent's provider picker lists
  the providers that serve a format the agent speaks, and a list that fails
  to load says so instead of showing no providers.
- **Toggling an agent no longer clears its models** — the enable switch, the
  Pi and Cursor saves and the detail page now send the agent's whole
  provider binding (provider, format and models), read fresh from the
  server just before the write, so a binding saved on the desktop meanwhile
  is kept. On codeg 0.50.1 Claude Code's model slots (now with Fable) and
  Gemini's model are edited on the binding; the native config's model keys
  follow the saved binding, and if you edited a binding that changed
  elsewhere you're asked before it's overwritten.
- **Claude provider models keep their extra settings** — saving a Claude
  Code provider no longer drops its Fable model, custom model option or
  picker models.
- **Expert switches work again on codeg 0.46+** — an expert's detail page
  reads every agent's link state from the server's bulk snapshot and turns
  experts on and off through the batch link endpoint, then re-reads the
  state (a shared skills folder changes other agents too). An agent without
  a skills folder, an expert whose name one of your own skills holds, and
  a change that would reach agents sharing a folder each say why instead of
  failing.
- **No personal-assistant sessions in the lists** — conversations the
  desktop's personal assistant dispatches (codeg 0.49+) no longer show up
  in Chats, Activity, project counts or search, and its working folder
  never appears as an empty group, as on the desktop. A link to one still
  opens it.
- **An Antigravity failure is said once** — when Antigravity sends its
  account of a failed turn (quota, region, an MCP server that won't start)
  as reply text too, the live reply now shows it only as the failure line,
  keeping whatever else the reply said; reopening a session mid-failure
  shows the same line.
- **A turn a Codex hook blocked shows as failed** — when a Codex hook blocks
  or stops a turn (codeg 0.46+), the reply ends with a failure line giving
  the hook's reason, instead of looking as if the agent said nothing.
- **Skills on codeg 0.46+** — a new skill whose id is already taken is
  refused (shown under the ID field) instead of overwriting the existing
  one. Deleting first asks the server what it would remove — the folder or
  only a link, and which other agents reading the same folder lose it too —
  and checks again just before deleting: if anything changed meanwhile,
  nothing is deleted and you're asked to confirm the new state. Skills
  Codeg manages (packs, SRN Harness, custom skills, plugins) open read-only
  and say where they come from. New and delete stay off until the server's
  version is confirmed.

## [1.1.0] - 2026-11-15

### Added

- **codeg 0.44 support** — replies ride out 0.44's non-fatal errors and
  reconnects (resume from the last event, replay, de-duplicate), and the
  agent's own retries and reconnects show above the composer.
- **Activity timeline** — every reply is drawn as the web's foldable timeline:
  a header with its steps, failures and duration; thoughts; grouped explore and
  command runs; edits with their +/− counts; what an exit code means; the plan;
  task checklists; Codex `/goal` runs; background tasks; delegations drawn as
  the agent that took them; context compactions with their counts and summary.
- Fork a conversation from any reply, and jump between your messages with the
  message navigator.
- Write while a turn runs: queue the message, or steer the running turn with it.
- Composer: `/` commands and skills, `@` mentions for workspace files and
  agents, and the agent's predicted next prompt.
- What runs beside a turn — background tasks, sub-agents, delegations — in one
  chip, each stoppable; turns started by another client are followed live.
- Permission cards with the agent's reason, its safer default and the host,
  plus the queue of pending requests and how each was answered.
- Codex `<proposed_plan>` plan cards, Mermaid diagrams, an opt-in HTML preview,
  Markdown images and task lists, json-render cards.
- Tags: tag conversations, filter the Chats list by tag, and manage and
  reorder tags; tags show on Chats, Activity and Search rows.
- Move a conversation — or several at once from selection mode — to another
  folder.
- Agents: Cursor, custom agents (codeg 0.23), the eight agents built in since
  codeg 0.24, a Grok sub-agent viewer, cline's on/off options, Kimi's reasoning
  settings, and pi's project-trust prompt.
- Session states: needs a restart, Remote Control on, couldn't load; pause or
  clear a session's goal.
- Long transcripts load in windows instead of all at once.

### Changed

- A streaming reply is followed smoothly to its last line, with or without the
  keyboard up.
- Switching tabs redraws only the tab bar, and returning to a tab refetches
  less.
- A reply's steps read in a quieter grey than its answer; your messages sit in
  fully rounded bubbles.
- A folder's full list keeps its own navigation: Back from a conversation
  returns to the list.
- Attached images are sent the way each agent accepts them.
- The Chinese interface is fully translated.
- Apple signing now uses an ignored local configuration instead of a committed
  development team identifier.

### Fixed

- The transcript re-anchors after a context compaction instead of freezing.
- Tool calls whose result never arrived no longer spin forever.
- A reply's final answer is kept when the transcript is read back early, and a
  previous turn's end is no longer taken for the new send's.
- Keys are left to the input method while it composes.
- Editing an MCP server keeps it on every agent it had, and nothing is saved
  while an agent's config can't be read; Kimi keeps its thinking settings when
  its API key is saved.
- A live Codex search that found nothing shows as a success.
- The Chats list refreshes when a turn ends.

## [1.0.1] - 2026-07-07

### Added

- **New agent types** — CodeBuddy, Kimi Code, and Pi.
- One-command release automation: `scripts/release.sh` bumps the version, files
  the release notes, tags, pushes, and creates a GitHub Release (with an
  optional `--archive` App Store Connect upload leg).
- This `CHANGELOG.md` as the home for version notes.

### Changed

- The app version is now single-sourced from `MARKETING_VERSION` /
  `CURRENT_PROJECT_VERSION` in `project.yml`.

### Fixed

- Streaming no longer rebuilds the entire transcript on every token, keeping
  long sessions smooth.
- The pending approval card is restored after a mid-turn stream reconnect.
- `Info.plist` no longer hardcodes `CFBundleShortVersionString`, which had
  silently overridden `MARKETING_VERSION` so version bumps didn't take effect.

## [1.0.0] - 2026-06-07

### Added

- Initial Codeg for iOS release.
