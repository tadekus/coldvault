#!/usr/bin/env bash
# Update ColdVault on this machine — the master or an agent, worked out by
# itself — to the latest version, then rebuild and restart it.
#
#   ./update.sh             update, unless an upload or download is running here
#   ./update.sh --force     update even while one is running (it is interrupted)
#   ./update.sh --check     only say whether there's a new version; change nothing
#   ./update.sh --rebuild   rebuild and restart even if nothing new was pulled
#   ./update.sh --agent | --master   say which this is, instead of detecting it
#
# What it does:
#   1. Works out the role: an agent if .env says COLDVAULT_ROLE=agent or sets
#      COLDVAULT_MASTER_URL, or a coldvault-agent container exists; else master.
#      It then uses the right compose files (agent: docker-compose.agent.yml plus
#      docker-compose.override.yml if present; master: plain docker compose).
#   2. Asks the running ColdVault whether it is uploading or downloading, and
#      stops if so — restarting would interrupt it. On the master it also says
#      which agents still have work (they wait for the master and carry on).
#   3. git pull (fast-forward only — local edits to tracked files stop it), then
#      runs the freshly pulled copy of this script for the rest.
#   4. ./env-check.sh (lists new settings; never changes .env), then
#      docker compose up -d --build, and waits for the new version to answer.
#
# Exit status: 0 = updated or already up to date, 1 = refused or failed.

set -euo pipefail

main() {
  local here force=0 check=0 rebuild=0 role="" pulled=0
  here=$(cd "$(dirname "$0")" && pwd)
  cd "$here"

  for arg in "$@"; do
    case "$arg" in
      -f|--force) force=1 ;;
      --check) check=1 ;;
      --rebuild) rebuild=1 ;;
      --agent) role=agent ;;
      --master) role=master ;;
      --pulled) pulled=1 ;;          # internal: the copy re-run after git pull
      -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; return 0 ;;
      *) echo "unknown option: $arg (try --help)" >&2; return 1 ;;
    esac
  done

  [ -f .env ] || { echo "no .env in $here — set ColdVault up first (see README)" >&2; return 1; }
  command -v docker >/dev/null || { echo "docker not found" >&2; return 1; }

  # --- 1. role -> compose files and container -------------------------------
  if [ -z "$role" ]; then
    if grep -qE '^[[:space:]]*COLDVAULT_ROLE=agent' .env \
       || grep -qE '^[[:space:]]*COLDVAULT_MASTER_URL=[^[:space:]]' .env \
       || docker ps -a --format '{{.Names}}' | grep -qx coldvault-agent; then
      role=agent
    else
      role=master
    fi
  fi
  local -a compose
  local container
  if [ "$role" = agent ]; then
    compose=(docker compose -f docker-compose.agent.yml)
    [ -f docker-compose.override.yml ] && compose+=(-f docker-compose.override.yml)
    container=coldvault-agent
  else
    compose=(docker compose)
    container=coldvault
  fi

  local before
  before=$(current_version)
  if [ "$pulled" -eq 0 ]; then
    echo "ColdVault $role on $(hostname) — version ${before:-?}"
  fi

  # --- 3a. anything new? ----------------------------------------------------
  if [ "$pulled" -eq 0 ]; then
    local branch upstream behind
    branch=$(git rev-parse --abbrev-ref HEAD)
    upstream=$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)
    [ -n "$upstream" ] || { echo "branch $branch tracks no remote branch — run: git branch -u origin/main" >&2; return 1; }
    echo "· checking $(git remote get-url "${upstream%%/*}") …"
    git fetch --quiet --tags "${upstream%%/*}"
    behind=$(git rev-list --count "HEAD..$upstream")
    if [ "$behind" -eq 0 ]; then
      echo "✔ already up to date (${before:-?})"
      [ "$check" -eq 1 ] && return 0
      if [ "$rebuild" -eq 0 ]; then
        running_version_differs "$before" || return 0
        echo "· but the running container is on another version — rebuilding"
      fi
    else
      echo "· new: $(git show "$upstream:app/version.py" 2>/dev/null | sed -nE 's/^VERSION *= *"([^"]+)".*/\1/p') ($behind commit(s))"
      git --no-pager log --oneline --no-decorate "HEAD..$upstream" | sed 's/^/    /' | head -15
      [ "$check" -eq 1 ] && return 0
    fi
  fi

  # --- 2. busy? -------------------------------------------------------------
  local busy=""
  [ "$pulled" -eq 0 ] && busy=$(busy_report "$container" "$role")
  if [ -n "$busy" ]; then
    echo "$busy" | sed 's/^/  /'
    if echo "$busy" | grep -q '^BUSY'; then
      if [ "$force" -eq 0 ]; then
        echo "✘ not updating: restarting now would interrupt that. Run again when it's" >&2
        echo "  finished, or use ./update.sh --force to interrupt it anyway." >&2
        return 1
      fi
      echo "! --force: interrupting it"
    fi
  fi

  # --- 3b. pull, then hand over to the new copy of this script --------------
  if [ "$pulled" -eq 0 ] && [ "$behind" -gt 0 ]; then
    echo "· git pull"
    if ! git pull --ff-only --quiet; then
      echo "✘ git pull failed — see above. Local edits to tracked files? Check: git status" >&2
      return 1
    fi
    local -a again=(--pulled "--$role")
    [ "$force" -eq 1 ] && again+=(--force)
    exec "$here/update.sh" "${again[@]}"
  fi

  # --- 4. settings, rebuild, wait -------------------------------------------
  echo "· checking .env against the example"
  ./env-check.sh | sed 's/^/    /' || true

  echo "· rebuilding and restarting ($role)"
  "${compose[@]}" up -d --build

  local want got="" i
  want=$(current_version)
  for i in $(seq 1 30); do
    got=$(health "$container" | sed -nE 's/.*"version": *"([^"]+)".*/\1/p')
    [ "$got" = "$want" ] && break
    sleep 2
  done
  if [ "$got" = "$want" ]; then
    echo "✔ ColdVault $role is running $want"
    [ "$role" = master ] && echo "  Hard-refresh the browser (Cmd+Shift+R) to load the new UI."
    return 0
  fi
  echo "✘ the container didn't answer with version $want within a minute. Look at:" >&2
  echo "  ${compose[*]} logs --tail 50" >&2
  return 1
}

current_version() {
  sed -nE 's/^VERSION *= *"([^"]+)".*/\1/p' app/version.py 2>/dev/null
}

# The running container's /health, from inside it (no host port or URL needed).
health() {
  docker exec "$1" python -c '
import sys, urllib.request, urllib.error
try:
    print(urllib.request.urlopen("http://127.0.0.1:9999/health", timeout=10).read().decode())
except urllib.error.HTTPError as e:   # 503 still carries the body
    print(e.read().decode())
' 2>/dev/null || true
}

running_version_differs() {
  local got
  got=$(health "$container" | sed -nE 's/.*"version": *"([^"]+)".*/\1/p')
  [ -n "$got" ] && [ "$got" != "$1" ]
}

# Lines starting BUSY block the update; others are information.
busy_report() {
  local container=$1 role=$2
  docker ps --format '{{.Names}}' | grep -qx "$container" || return 0
  docker exec -i "$container" python -c '
import json, sys, urllib.request, urllib.error
role = sys.argv[1]
try:
    raw = urllib.request.urlopen("http://127.0.0.1:9999/health", timeout=10).read()
except urllib.error.HTTPError as e:
    raw = e.read()
except Exception as e:
    print(f"(could not ask the running ColdVault whether it is busy: {e})"); sys.exit()
h = json.loads(raw)
def g(d, k, dflt="-"):
    v = d.get(k)
    return dflt if v in (None, "") else v
if role == "agent":
    a = h.get("activity") or {}
    if a.get("upload_session") or a.get("upload_queue"):
        print("BUSY uploading: session #%s, %s queued" % (g(a, "upload_session"), g(a, "upload_queue", 0)))
    if a.get("download_session") or a.get("download_queue"):
        print("BUSY downloading: session #%s, %s queued" % (g(a, "download_session"), g(a, "download_queue", 0)))
else:
    u, d = h.get("uploads") or {}, h.get("downloads") or {}
    act = u.get("active") or {}
    if u.get("running") or u.get("queued"):
        what = ("session #%s %s" % (g(u, "current_session"), act.get("label") or "")).strip() \
            if u.get("running") else "nothing running yet"
        print("BUSY uploading: %s, %s queued" % (what, g(u, "queued", 0)))
    if d.get("running") or d.get("queued"):
        print("BUSY downloading: session #%s, %s queued" % (g(d, "current_session"), g(d, "queued", 0)))
    for ag in h.get("agents") or []:
        p = ag.get("pending") or {}
        if p.get("uploads") or p.get("downloads"):
            print("note: agent %s has work running. It waits while the master restarts and "
                  "carries on; only a master down for over COLDVAULT_AGENT_FAIL_MINUTES "
                  "(default 10) fails its session." % ag.get("name"))
' "$role" 2>/dev/null || true
}

main "$@"; exit $?
