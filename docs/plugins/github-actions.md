# GitHub Actions failure alerts

The `github` plugin watches the workflow runs of the repositories in `@powerkit_plugin_github_repos`.
It shows how many workflows are failing and alerts you when a new failure appears.
Press `prefix + M-g` to list the failures and act on a run.

## Setup

Add `github` to your configured plugins and list the repositories:

```tmux
set -g @powerkit_plugins "github,datetime"
set -g @powerkit_plugin_github_repos "owner/repo,owner/other"
```

Only the listed repositories are watched. The `gh` default repository is not used for Actions. Entries that are not `owner/repo` are skipped for Actions.

The plugin needs `curl`, and it needs `jq` for Actions alerts.
Without `jq` it keeps counting issues and pull requests and reports a degraded state.

The token is the first of these that is set:

1. `@powerkit_plugin_github_token`
2. `GITHUB_TOKEN`
3. `GH_TOKEN`
4. `gh auth token`

Reading workflow runs needs Actions read access: a classic token needs `repo` for a private repository, a fine-grained token needs Actions read, and a public repository needs neither.
Rerunning jobs from the popup calls `gh`, which uses `GH_TOKEN` or `GITHUB_TOKEN` from the environment when either is set, and the `gh` login otherwise. That credential needs Actions write access.

## Options

| Option | Default | Meaning |
| ------ | ------- | ------- |
| `@powerkit_plugin_github_actions_enabled` | `true` | Set to `false` to stop collecting workflow runs. |
| `@powerkit_plugin_github_actions_branches` | `@default` | Branches to watch. |
| `@powerkit_plugin_github_actions_events` | `push,release,workflow_dispatch,repository_dispatch` | Workflow run events to watch. |
| `@powerkit_plugin_github_actions_notification` | `tmux` | `none`, `tmux`, `system` or `both`. |
| `@powerkit_plugin_github_keybinding_actions` | `M-g` | Key that opens the failure list. An empty value skips the binding. |
| `@powerkit_plugin_github_popup_width` | `60%` | Popup width. |
| `@powerkit_plugin_github_popup_height` | `80%` | Popup height. |
| `@powerkit_plugin_github_icon_actions` | alert-circle icon | Icon shown before the failure count. |

### Branch scope

- `@default` is the default branch of each repository.
- `@default,beta` is the default branch plus `beta`.
- `main,beta` is only `main` and `beta`.

An empty value means `@default`. A name must start with a letter, a digit or `_`, and only ASCII names are accepted. Names with spaces or other invalid characters are dropped.
If no valid name remains, the plugin watches no branch and reports a degraded state. It never widens the scope.

### Events

The default list leaves out pull request, `dynamic` and `schedule` runs. Add them to the list to watch them.
An empty value means the default list, and names are lowercased. An events list with no valid name leaves the plugin degraded, like an invalid branch scope.

## What counts as a failure

For each workflow the plugin takes the most recent completed run on a watched branch, for a watched event, that ended in `success`, `failure` or `timed_out`.
Branches are not tracked separately: with `main,beta` in scope, a newer success on `beta` resolves a failure on `main`.

- If that run is a `failure` or a `timed_out`, the workflow is an active failure.
- If it is a `success`, the workflow is resolved.
- `cancelled`, `skipped` and other conclusions are ignored.

Only the 100 most recent completed runs of a repository are inspected, across every event and branch, because filtering happens after the request. A failure older than that window counts as resolved.

## Status segment and health

The failure count is shown first: `1a` in simple format, or the icon and the number in detailed format.
One or more unmuted failures set the health to `error`, so the segment stays visible with `show_only_on_threshold`.
An Actions request error sets the state to `degraded`. Health still reports `error` while cached failures are shown.

## Notifications

A notification is sent once for each new failing run id. A muted run is never notified.

- `tmux` shows a tmux message.
- `system` uses `osascript` on macOS and `notify-send` on Linux.
- `both` uses both channels.
- `none` disables notifications.

An unknown value falls back to `tmux`. A missing notifier command is ignored.
Notified and muted run ids are kept in the PowerKit cache and rewritten on every successful collection, so they live as long as the plugin keeps collecting.
A run id notifies once: a rerun that fails again keeps the same id and does not notify a second time.
A mute stays with its run id, so a rerun of a muted run stays hidden.

## Popup

`prefix + M-g` lists the active failures with repository, workflow, branch and age.
It needs `fzf` and `jq`, and shows a message when either is missing.

Select a run, then select an action:

- `open` opens the run page with `gh run view --web`. If `gh` is missing or fails, the run URL is opened with the system browser, and only when it is an `https://` URL.
- `rerun failed jobs` runs `gh run rerun <id> --repo <repo> --failed`. It needs `gh` and runs only when you select it.
- `mute this run` hides the run from the list and from the count. The mute stays with that run id, including after a rerun.

Cancelling the action prompt does nothing.
The status segment applies a mute at its next collection, usually within `cache_ttl` plus two status intervals.

## API requests

Each collection makes one `GET /repos/{owner}/{repo}/actions/runs?status=completed&per_page=100` request per repository.
When the scope includes `@default`, the default branch is read from `GET /repos/{owner}/{repo}` and cached for a day. A very long `owner/repo` skips that cache and is read on every collection.

- If some repositories fail, the plugin keeps the last known failures of those repositories and refreshes the others.
- If every repository fails, it keeps the last known failures and reports a degraded state.
- Active failures are cached for 30 days.
