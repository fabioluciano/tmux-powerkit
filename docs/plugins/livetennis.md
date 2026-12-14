# Live tennis

`livetennis` shows the first live match from the Live Tennis API, with player names and the game score.
It shows the tiebreak and the current points when the API reports them.
A missing score is shown as `score unavailable`.
The player name filter runs locally and ignores letter case (ASCII letters only).

## Setup

Install `curl` and `jq`. The plugin works on Linux and macOS.

Export `LIVETENNIS_API_KEY` before you start the tmux server. To keep the key out of your shell history:

```bash
read -rs -p 'Live Tennis API key: ' LIVETENNIS_API_KEY
export LIVETENNIS_API_KEY
tmux
```

A tmux server that is already running must receive that variable before the plugin can use it.
The plugin sends the key only in the request header, through curl's stdin.
The key never appears in command arguments, and it is replaced with `[redacted]` if the API echoes it back.

Add `livetennis` to your configured plugins:

```tmux
set -g @powerkit_plugins "livetennis,datetime"
set -g @powerkit_plugin_livetennis_player ""
set -g @powerkit_plugin_livetennis_cache_ttl "900"
```

- `player`: shows the first live match whose player name contains this text. It does not make an extra API request.
- `cache_ttl`: the minimum number of seconds between API requests. The default, 900, makes at most 96 requests a day, which stays inside the free plan's 100.

## Request limits and freshness

The plugin calls `GET /matches?status=live&limit=200` over HTTPS with the `X-API-Key` header. It refuses redirects.
It uses the PowerKit cache, like the other plugins:

- A failed or malformed response keeps the last good data, shown with stale (darker) colors.
- A successful empty response shows `No live matches`.
- A page that the API reports as incomplete is labeled `(partial)` and gets warning health.

Every request counts against your plan. These actions can use more requests than `cache_ttl` suggests:

- Clearing the PowerKit cache (`prefix + C-d`).
- Several tmux servers running at the same time.
- Other applications that use the same API key.

Field names are listed in the [API specification](https://docs.livetennisapi.com/openapi.yaml).
