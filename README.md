# zsh-render-status

A zsh plugin that shows [Render](https://render.com) deploy status in your prompt. Detects Render projects automatically and updates live.

```
◑ ~/projects/my-app %                    # partial - some services not yet deployed
● ~/projects/api %                        # all services live
✗ ~/projects/broken %                     # deploy failed
○ ~/projects/new-thing %                  # not yet deployed
~/projects/not-on-render %                # nothing shown
```

## Claude Code integration

If you use [Claude Code](https://docs.anthropic.com/en/docs/claude-code), you can also see Render deploy status in the Claude Code status line. After installing this plugin, run `/statusline` inside Claude Code to configure it.

## How it works

- If the current directory has a `render.yaml`, services are matched by name from the blueprint
- Otherwise, if it's a git repo, the origin remote URL is matched against your Render services
- Status is fetched **asynchronously** in the background — your prompt is never blocked
- Results are cached and auto-refreshed every 30 seconds, even without typing a new command

## Requirements

- [Render CLI](https://docs.render.com/cli) (`render`) — authenticated via `render login`
- [jq](https://jqlang.github.io/jq/) — for JSON parsing
- zsh 5.0+

## Install

### Manual

Clone the repo and source the plugin in your `.zshrc`:

```zsh
git clone https://github.com/josiahg/zsh-render-status.git ~/.zsh/zsh-render-status
```

Add to `~/.zshrc`:

```zsh
source ~/.zsh/zsh-render-status/render-deploy-status.zsh
setopt PROMPT_SUBST
```

Then add `$render_deploy_status` to your prompt. For example, to prepend it to your existing prompt:

```zsh
PS1='${render_deploy_status:+${render_deploy_status} }'"$PS1"
```

Or on the right side:

```zsh
RPS1='${render_deploy_status}'
```

### With a plugin manager

<details>
<summary>zinit</summary>

```zsh
zinit light josiahg/zsh-render-status
setopt PROMPT_SUBST
PS1='${render_deploy_status:+${render_deploy_status} }'"$PS1"
```
</details>

<details>
<summary>antigen</summary>

```zsh
antigen bundle josiahg/zsh-render-status
setopt PROMPT_SUBST
PS1='${render_deploy_status:+${render_deploy_status} }'"$PS1"
```
</details>

<details>
<summary>zplug</summary>

```zsh
zplug "josiahg/zsh-render-status"
setopt PROMPT_SUBST
PS1='${render_deploy_status:+${render_deploy_status} }'"$PS1"
```
</details>

## Status indicators

| Symbol | Color  | Meaning                                         |
|--------|--------|--------------------------------------------------|
| `●`    | green  | All services deployed and live                   |
| `◐`    | yellow | A deploy is currently in progress                |
| `◑`    | yellow | Partial — some services deployed, some not       |
| `✗`    | red    | Most recent deploy failed or was canceled         |
| `○`    | gray   | Not yet deployed                                 |
| `⋯`    | cyan   | Checking status (first load)                     |
| *(none)* |      | Not a Render project                             |

## Configuration

Set these **before** sourcing the plugin:

```zsh
# How often to refresh status (default: 30 seconds)
RENDER_STATUS_INTERVAL=30

# "short" = just the symbol, "long" = text with per-service detail
RENDER_STATUS_FORMAT=short

source ~/.zsh/zsh-render-status/render-deploy-status.zsh
```

### Long format example

```
render: partial [my-app: live, my-worker: not released] ~/projects/my-app %
```

## Commands

| Command | Description |
|---------|-------------|
| `render_status_refresh` | Force an immediate status refresh |
| `render_status_short` | Print the short-format status |
| `render_status_long` | Print the long-format status |

## How detection works

### With `render.yaml`

Service names are read from the `services:` section of your `render.yaml` / `render.yml`. Each name is looked up in Render deploy status is checked via `render deploys list`

### Without `render.yaml`

The git remote URL (`origin`) is compared against the repo URLs of all your Render services. Any services with a matching repo are tracked.

