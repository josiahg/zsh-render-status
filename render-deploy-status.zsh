# render-deploy-status.zsh - Render deploy status in zsh prompt
#
# Shows deploy status for Render projects. Works two ways:
#   1. render.yaml present: matches services by name from the blueprint
#   2. No render.yaml: matches services by git remote URL
#
# Fetches status asynchronously and caches to avoid blocking the prompt.
# Auto-refreshes periodically even without user input.
#
# Configuration (set before sourcing):
#   RENDER_STATUS_INTERVAL  - Refresh interval in seconds (default: 30)
#   RENDER_STATUS_FORMAT    - "short" or "long" (default: short)
#
# Prompt integration:
#   Use $render_deploy_status in PS1/RPS1, e.g.:
#     PS1='${render_deploy_status:+${render_deploy_status} }'"$PS1"
#
# Functions for manual use:
#   render_status_short  - Print short status
#   render_status_long   - Print long status
#   render_status_refresh - Force a refresh now

# --- Load modules ---
zmodload -F zsh/stat b:zstat 2>/dev/null
zmodload zsh/datetime 2>/dev/null

# --- Configuration ---
typeset -g RENDER_STATUS_INTERVAL=${RENDER_STATUS_INTERVAL:-30}
typeset -g RENDER_STATUS_FORMAT=${RENDER_STATUS_FORMAT:-short}
typeset -g _RENDER_CACHE_DIR="${TMPDIR:-/tmp}/zsh-render-status-${UID}"
typeset -g _RENDER_FETCH_PID=""
typeset -g render_deploy_status=""

# --- Helpers ---

_render_hash() {
  if command -v md5 &>/dev/null; then
    md5 -q -s "$1"
  elif command -v md5sum &>/dev/null; then
    echo -n "$1" | md5sum | cut -d' ' -f1
  else
    echo "$1" | tr '/' '_'
  fi
}

_render_cache_file() {
  echo "${_RENDER_CACHE_DIR}/$(_render_hash "${1:-$PWD}")"
}

_render_has_yaml() {
  [[ -f "${1:-$PWD}/render.yaml" ]] || [[ -f "${1:-$PWD}/render.yml" ]]
}

_render_is_git_repo() {
  git -C "${1:-$PWD}" rev-parse --is-inside-work-tree &>/dev/null
}

# Normalize a git URL to "owner/repo" for comparison
_render_normalize_repo() {
  local url="$1"
  url="${url%.git}"                          # strip .git suffix
  url="${url#https://github.com/}"           # strip https prefix
  url="${url#http://github.com/}"
  url="${url#git@github.com:}"               # strip ssh prefix
  url="${url#https://gitlab.com/}"
  url="${url#git@gitlab.com:}"
  url="${url#https://bitbucket.org/}"
  url="${url#git@bitbucket.org:}"
  echo "$url"
}

_render_is_render_project() {
  _render_has_yaml "${1:-$PWD}" && return 0
  _render_is_git_repo "${1:-$PWD}" && return 0
  return 1
}

_render_mtime() {
  if (( ${+builtins[zstat]} )); then
    zstat +mtime "$1" 2>/dev/null || echo 0
  elif [[ "$(uname)" == "Darwin" ]]; then
    stat -f %m "$1" 2>/dev/null || echo 0
  else
    stat -c %Y "$1" 2>/dev/null || echo 0
  fi
}

_render_now() {
  if (( ${+EPOCHSECONDS} )); then
    echo "$EPOCHSECONDS"
  else
    date +%s
  fi
}

# Extract service names from render.yaml
_render_yaml_service_names() {
  local yaml_file="${1:-$PWD}/render.yaml"
  [[ -f "$yaml_file" ]] || yaml_file="${1:-$PWD}/render.yml"
  [[ -f "$yaml_file" ]] || return 1

  awk '
    /^services:/ { in_svc=1; next }
    /^[^ ]/ { in_svc=0 }
    in_svc && /^    name:/ {
      sub(/^    name:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      gsub(/"/, "")
      gsub(/'"'"'/, "")
      print
    }
  ' "$yaml_file"
}

# Check deploy status for a single service ID, print "name|status_key|detail"
_render_check_deploy() {
  local name="$1" svc_id="$2"

  local latest
  latest=$(render deploys list "$svc_id" -o json 2>/dev/null \
    | jq -r '.[0].status // empty' 2>/dev/null)

  if [[ -z "$latest" ]]; then
    echo "${name}|missing|no deploys"
  else
    case "$latest" in
      live)                                echo "${name}|live|live" ;;
      created|build_in_progress|update_in_progress) echo "${name}|deploying|deploying" ;;
      build_failed|update_failed)          echo "${name}|error|failed" ;;
      canceled)                            echo "${name}|error|canceled" ;;
      deactivated)                         echo "${name}|live|deactivated" ;;
      *)                                   echo "${name}|error|${latest}" ;;
    esac
  fi
}

# --- Background fetch worker ---
_render_fetch_worker() {
  local dir="$1"
  local cache_file="$2"

  mkdir -p "${_RENDER_CACHE_DIR}" 2>/dev/null

  if ! command -v render &>/dev/null; then
    echo "error|!|render: CLI not found" > "$cache_file"
    return 1
  fi

  if ! command -v jq &>/dev/null; then
    echo "error|!|render: jq not found" > "$cache_file"
    return 1
  fi

  # Get all services from Render (needed for both paths)
  local services_json
  services_json=$(render services -o json 2>/dev/null)
  if [[ $? -ne 0 ]] || [[ -z "$services_json" ]]; then
    echo "error|!|render: API error" > "$cache_file"
    return 1
  fi

  local -a details
  local has_live=0 has_missing=0 has_deploying=0 has_error=0

  if _render_has_yaml "$dir"; then
    # --- Path 1: render.yaml present - match by service name ---
    local -a yaml_names
    yaml_names=("${(@f)$(_render_yaml_service_names "$dir")}")

    if [[ ${#yaml_names[@]} -eq 0 ]] || [[ -z "${yaml_names[1]}" ]]; then
      echo "not_deployed|○|render: no services defined" > "$cache_file"
      return 0
    fi

    local svc_id result rname rest rkey rdetail wf_versions wf_rc

    for name in "${yaml_names[@]}"; do
      [[ -z "$name" ]] && continue

      # Try regular service
      svc_id=$(printf '%s' "$services_json" | jq -r --arg n "$name" \
        '[.[] | select(.service.name == $n) | .service.id] | first // empty' 2>/dev/null)

      if [[ -n "$svc_id" ]]; then
        result=$(_render_check_deploy "$name" "$svc_id")
        rname="${result%%|*}"
        rest="${result#*|}"
        rkey="${rest%%|*}"
        rdetail="${rest#*|}"
        details+=("${rname}: ${rdetail}")
        case "$rkey" in
          live) has_live=1 ;; deploying) has_deploying=1 ;; error) has_error=1 ;; missing) has_missing=1 ;;
        esac
      else
        # Try as a workflow
        wf_versions=$(render ea versions list "$name" -o json 2>/dev/null)
        wf_rc=$?

        if [[ $wf_rc -eq 0 ]] && [[ -n "$wf_versions" ]] && [[ "$wf_versions" != "[]" ]]; then
          details+=("${name}: released")
          has_live=1
        elif [[ $wf_rc -eq 0 ]]; then
          details+=("${name}: not released")
          has_missing=1
        else
          details+=("${name}: not on Render")
          has_missing=1
        fi
      fi
    done

  elif _render_is_git_repo "$dir"; then
    # --- Path 2: no render.yaml - match by git remote URL ---
    local local_remote
    local_remote=$(git -C "$dir" remote get-url origin 2>/dev/null)

    if [[ -z "$local_remote" ]]; then
      echo "" > "$cache_file"
      return 0
    fi

    local local_normalized
    local_normalized=$(_render_normalize_repo "$local_remote")

    # Find all Render services whose repo matches this git remote
    local matched_json
    matched_json=$(printf '%s' "$services_json" | jq -r --arg repo "$local_normalized" \
      '[.[] | select(.service.repo != null) |
        select((.service.repo | gsub("^https?://[^/]+/"; "") | gsub("\\.git$"; "")) == $repo) |
        {name: .service.name, id: .service.id}]' 2>/dev/null)

    local match_count
    match_count=$(printf '%s' "$matched_json" | jq 'length' 2>/dev/null)

    if [[ "$match_count" == "0" ]] || [[ -z "$match_count" ]]; then
      # Not a Render project
      echo "" > "$cache_file"
      return 0
    fi

    # Check deploys for each matched service
    local i=0 svc_name svc_id result rname rest rkey rdetail
    while (( i < match_count )); do
      svc_name=$(printf '%s' "$matched_json" | jq -r ".[$i].name" 2>/dev/null)
      svc_id=$(printf '%s' "$matched_json" | jq -r ".[$i].id" 2>/dev/null)

      result=$(_render_check_deploy "$svc_name" "$svc_id")
      rname="${result%%|*}"
      rest="${result#*|}"
      rkey="${rest%%|*}"
      rdetail="${rest#*|}"
      details+=("${rname}: ${rdetail}")
      case "$rkey" in
        live) has_live=1 ;; deploying) has_deploying=1 ;; error) has_error=1 ;; missing) has_missing=1 ;;
      esac

      (( i++ ))
    done
  else
    # Not a git repo and no render.yaml
    echo "" > "$cache_file"
    return 0
  fi

  # Determine aggregate (priority: deploying > error > partial > not_deployed > deployed)
  local aggregate
  if (( has_deploying )); then
    aggregate="deploying"
  elif (( has_error )); then
    aggregate="error"
  elif (( has_missing && has_live )); then
    aggregate="partial"
  elif (( has_missing )); then
    aggregate="not_deployed"
  else
    aggregate="deployed"
  fi

  local short_sym long_text
  case "$aggregate" in
    deployed)     short_sym="●";  long_text="render: deployed" ;;
    deploying)    short_sym="◐";  long_text="render: deploying" ;;
    error)        short_sym="✗";  long_text="render: error" ;;
    partial)      short_sym="◑";  long_text="render: partial" ;;
    not_deployed) short_sym="○";  long_text="render: not deployed" ;;
  esac

  local detail_str="${(j:, :)details}"
  long_text="${long_text} [${detail_str}]"

  echo "${aggregate}|${short_sym}|${long_text}" > "$cache_file"
}

# --- Status reading ---

_render_format_status() {
  local status_key="$1" short_sym="$2" long_text="$3"

  local -A colors=(
    [deployed]="%F{green}"
    [deploying]="%F{yellow}"
    [error]="%F{red}"
    [partial]="%F{yellow}"
    [not_deployed]="%F{240}"
    [checking]="%F{cyan}"
  )
  local color="${colors[$status_key]:-${colors[checking]}}"

  _RENDER_SHORT="${color}${short_sym}%f"
  _RENDER_LONG="${color}${long_text}%f"
}

_render_read_cache() {
  _RENDER_SHORT=""
  _RENDER_LONG=""

  if ! _render_is_render_project; then
    render_deploy_status=""
    return
  fi

  local cache_file=$(_render_cache_file)

  if [[ ! -f "$cache_file" ]]; then
    _render_format_status "checking" "⋯" "render: checking..."
  else
    local line
    line=$(<"$cache_file")
    if [[ -z "$line" ]]; then
      # Empty cache = not a Render project (git repo with no matching services)
      render_deploy_status=""
      return
    fi
    local status_key="${line%%|*}"
    local rest="${line#*|}"
    local short_sym="${rest%%|*}"
    local long_text="${rest#*|}"
    _render_format_status "$status_key" "$short_sym" "$long_text"
  fi

  if [[ "$RENDER_STATUS_FORMAT" == "long" ]]; then
    render_deploy_status="$_RENDER_LONG"
  else
    render_deploy_status="$_RENDER_SHORT"
  fi
}

# --- Async refresh ---

_render_maybe_refresh() {
  if ! _render_is_render_project; then return; fi

  # Don't start another fetch if one is running
  if [[ -n "$_RENDER_FETCH_PID" ]] && kill -0 "$_RENDER_FETCH_PID" 2>/dev/null; then
    return
  fi
  _RENDER_FETCH_PID=""

  local cache_file=$(_render_cache_file)
  local now=$(_render_now)
  local cache_age=$((RENDER_STATUS_INTERVAL + 1))

  if [[ -f "$cache_file" ]]; then
    local mtime=$(_render_mtime "$cache_file")
    cache_age=$((now - mtime))
  fi

  if (( cache_age >= RENDER_STATUS_INTERVAL )); then
    _render_fetch_worker "$PWD" "$cache_file" &>/dev/null &!
    _RENDER_FETCH_PID=$!
  fi
}

# --- Hooks ---

_render_precmd() {
  _render_read_cache
  _render_maybe_refresh
}

_render_chpwd() {
  _render_maybe_refresh
  _render_read_cache
}

# Periodic auto-refresh: fires every TMOUT seconds even with no input
_render_setup_timer() {
  if [[ -z "$TMOUT" ]] || (( TMOUT > RENDER_STATUS_INTERVAL )); then
    TMOUT=$RENDER_STATUS_INTERVAL
  fi
}

TRAPALRM() {
  _render_maybe_refresh
  _render_read_cache
  zle reset-prompt 2>/dev/null
}

autoload -Uz add-zsh-hook
add-zsh-hook precmd _render_precmd
add-zsh-hook chpwd _render_chpwd
_render_setup_timer

# --- Public functions ---

render_status_short() { _render_read_cache; echo -n "$_RENDER_SHORT" }
render_status_long()  { _render_read_cache; echo -n "$_RENDER_LONG" }

render_status_refresh() {
  local cache_file=$(_render_cache_file)
  [[ -f "$cache_file" ]] && rm -f "$cache_file"
  _RENDER_FETCH_PID=""
  _render_maybe_refresh
  echo "Render status refresh triggered."
}

# --- Cleanup ---
_render_cleanup() {
  [[ -n "$_RENDER_FETCH_PID" ]] && kill "$_RENDER_FETCH_PID" 2>/dev/null
}
add-zsh-hook zshexit _render_cleanup
