#!/usr/bin/env bash
# shellcheck disable=SC2016  # single-quoted $names here are jq variables
# orca.sh — the Orca executor and the Orca surface Loom needs (gaps #25, #26,
# #35, #36, #37). Owner, 2026-11-07: workers "only start or stop through
# orcacli", and all compute runs on the declared host, never the laptop.
#
#   orca.sh detect                  is the Orca CLI/runtime ready? (exit 0 = yes)
#   orca.sh hosts                   name, connected, selector per Orca host
#   orca.sh start <id> [--agent A]  worker-start, on the consumer's compute host
#   orca.sh harvest <id>            after Orca reports the worker done: fold
#                                   REPORT.md, commit, settle
#   orca.sh stop <id>               worker-stop; settle only on a confirmed stop
#   orca.sh release <id>            worker-release after collect
#   orca.sh discard <id>            owner drops uncollected work after terminals are gone
#   orca.sh show <id>               worker-show: is the dispatch settled?
#   orca.sh read <id>               worker-read into the evidence directory
#   orca.sh abandon <id>            worker-abandon; fencing, not a stop
#   orca.sh keep-open <id>          worker-keep-open
#   orca.sh list                    worker-list (reconciliation)
#   orca.sh request <request-id>    request-show
#   orca.sh peek                    check --peek (never check without --peek)
#   orca.sh inbox                   inbox
#   orca.sh send <id> --subject S [--body B]
#   orca.sh ask <id> --question Q
#   orca.sh reply --id M --body B
#   orca.sh gate create|resolve|list ...
#   orca.sh task create|update ...
#   orca.sh run create|use|current|show|list ...
#   orca.sh reference add|find|list ...
#   orca.sh worktree rm|ps|list ...
#   orca.sh repo                    repo show
#   orca.sh base-ref <ref>          repo set-base-ref
#   orca.sh automation create|list|run|remove ...
#
# Orca creates the worker's workspace (a new top-level worktree of the
# consumer checkout, which must be registered in Orca once) and supervises
# it. Loom never signals an Orca worker; a stale one is surfaced by status.sh
# for the owner. Orca wakes the conductor when a worker finishes: do not poll.
# Raw receipts use <id>.orca-*.receipt[.<random>] in $LOOM_STATE (never
# *.json: that suffix is reserved for assignment records).
set -euo pipefail
# shellcheck source=ops/lib.sh
source "${BASH_SOURCE[0]%/*}/lib.sh"
usage='usage: orca.sh detect | hosts | start <id> [--agent A] | reconcile <id> --dispatch D | harvest <id> | stop <id> | release <id> | discard <id> | show <id> | read <id> | abandon <id> | keep-open <id> | list [--run R] | request <request-id> | peek | inbox | send <id> --subject S [--body B] | ask <id> --question Q | reply --id M --body B | gate create|resolve|list | task create|update | run create|use|current|show|list | reference add|find|list | worktree rm|ps|list | repo | base-ref <ref> | automation create|list|run|remove'
[[ $# -ge 1 ]] || loom_error "$usage"
cmd=$1
shift

# First string value, anywhere in a JSON document, of the first listed key that
# appears (receipt shapes are Orca's, not loom's; search rather than assume).
receipt_get() {  # receipt_get <file> <key>...
    local key val
    for key in "${@:2}"; do
        val=$(jq -r --arg k "$key" '[.. | objects | .[$k]? | select(type == "string" and length > 0)] | first // empty' "$1")
        [[ -z $val ]] || { printf '%s' "$val"; return 0; }
    done
    return 1
}

# Read only the documented worker-show envelope, never arbitrary nested metadata.
worker_view() {
    jq -e '
      select(.ok == true) | .result |
      if .dispatch then
        {dispatch: .dispatch.id, task: .dispatch.taskId, run: .dispatch.runId,
         parent: .dispatch.followUpOf, workspace: (.projection.workspace.id // .worker.worktreeId),
         state: .dispatch.status, worker_state: .worker.state,
         worker_dispatch: .worker.dispatchId, projection_dispatch: .projection.dispatchId,
         completed_at: .dispatch.completedAt, outcome: .projection.outcome,
         durable: .projection.evidence.durable, live_status: .projection.evidence.liveStatus,
         liveness_reason: .projection.liveness.reason,
         liveness: .projection.liveness.verdict, terminal: .projection.resource.terminalState}
      else
        {dispatch: .dispatchId, task: .taskId, run: .runId, parent: .followUpOf,
         workspace: .workspace, state: .state, worker_state: .state,
         liveness: .liveness, terminal: .terminalState}
      end | select(.dispatch | type == "string" and length > 0)
    ' "$1"
}

# A retained terminal is resource accounting, not active work. Fresh live
# telemetry needs full, exact durable success before bypassing the live veto.
# Keep ordinary completion and the existing stale_status exception unchanged.
dispatch_state() {  # receipt, expected dispatch
    local view
    view=$(worker_view "$1" 2>/dev/null) || { printf unknown; return; }
    jq -r --arg d "$2" '
      def live_completion:
        .liveness == "live" and .state == "completed" and
        .worker_dispatch == $d and .worker_state == "succeeded" and
        .projection_dispatch == $d and .outcome == "succeeded" and
        .durable == true and .live_status == "fresh" and
        (.completed_at | (type == "string" and length > 0) or (type == "number" and . > 0));
      if .dispatch != $d then "unknown"
      elif (.worker_dispatch != null and .worker_dispatch != $d) or
           (.projection_dispatch != null and .projection_dispatch != $d) then "unknown"
      elif live_completion then "settled"
      elif (.liveness | IN("live", "working", "running")) or
           (.state | IN("active", "running", "starting", "ready", "dispatched")) then "active"
      elif .state == "completed" and
           (.worker_state | IN("failed", "stopped", "outcome_unknown", "running", "starting", "active", "working", "unknown", "unverifiable") | not) and
           (.outcome == null or (.outcome | IN("succeeded", "completed"))) and
           (.liveness == null or (.liveness | IN("idle", "exited", "absent", "completed")) or
            (.liveness == "unverifiable" and .liveness_reason == "stale_status" and
             .worker_dispatch == $d and .worker_state == "succeeded" and .outcome == "succeeded" and
             .durable == true and .live_status == "stale" and
             (.completed_at | (type == "string" and length > 0) or (type == "number" and . > 0))))
      then "settled" else "unknown" end
    ' <<< "$view"
}

# Every read/send gets a private, atomically created receipt. The random suffix
# must end the template for BSD/macOS mktemp; never rename or reuse old receipts.
new_receipt() { mktemp "$LOOM_STATE/$id.orca-$1.receipt.XXXXXX"; }

# Check a bounded, direct follow-up link. A follow-up has its own task, but
# must stay in the same Run and exact workspace as the recorded parent.
followup_link() {  # parent-view, child-view
    jq -ne --argjson p "$1" --argjson c "$2" '
      def nonempty: type == "string" and length > 0;
      ($p.dispatch | nonempty) and ($p.task | nonempty) and ($p.run | nonempty) and
      ($p.workspace | nonempty) and ($c.task | nonempty) and
      $c.parent == $p.dispatch and $c.dispatch != $p.dispatch and
      $c.task != $p.task and $c.run == $p.run and $c.workspace == $p.workspace
    ' >/dev/null
}

# Adopt only after chain validation; caller holds the assignment lock. Preserve
# the entire old record and evidence before clearing completion flags. Retain
# the last collection separately as the guarded ref baseline.
adopt_followup() {  # file, child-view, receipt, report boundary
    local file=$1 view=$2 receipt=$3 boundary=$4 archive old
    archive=$(mktemp -d "$LOOM_STATE/$id.history.XXXXXX")
    cp "$file" "$archive/assignment.receipt"
    for old in "$LOOM_STATE/$id.evidence" "$LOOM_STATE/$id.commit.log" "$LOOM_STATE/$id.orca-"*.receipt "$LOOM_STATE/$id.orca-"*.receipt.*; do
        [[ ! -e $old ]] || cp -R "$old" "$archive/"
    done
    loom_write "$file" '
      .executor.history = ((.executor.history // []) +
          [{dispatch: .executor.dispatch, task: .executor.task, state: .executor.state,
            archive: $archive, continued_at: (now | todateiso8601)}]) |
      .executor.dispatch = $v.dispatch | .executor.task = $v.task |
      .executor.state = "running" | .executor.followup_receipt = $receipt |
      .report_offset = $offset | .launched_at = (now | todateiso8601) |
      .previous_collected_sha = (.collected_sha // .previous_collected_sha) |
      del(.executor.terminal_state, .executor.settled_at, .executor.released, .executor.released_at, .executor.discarded, .collected_sha, .acked)
    ' --argjson v "$view" --arg archive "${archive##*/}" --arg receipt "${receipt##*/}" --argjson offset "$boundary"
}

orca_call() {  # orca_call <receipt> <args...>: run Orca, save its output
    local receipt=$1
    shift
    loom_orca "$@" > "$receipt" 2>&1
}

case $cmd in
detect)
    [[ $# == 0 ]] || loom_error "$usage"
    if runtime=$(loom_orca_ready); then
        printf 'orca ready: runtime %s\n' "$runtime"
    else
        printf 'orca not ready: CLI missing or runtime unreachable (orca status)\n'
        exit 1
    fi
    ;;

hosts)
    [[ $# == 0 ]] || loom_error "$usage"
    loom_orca host list --json | jq -r '.result.hosts[] | [.name, (.kind == "local" or .connected == true), (.selector // "--host \(.id)")] | @tsv'
    ;;

start)
    [[ $# == 1 || ( $# == 3 && $2 == --agent ) ]] || loom_error "$usage"
    id=$1
    want_agent=${3:-}
    loom_id "$id"
    [[ -z $want_agent || $want_agent =~ ^[a-z0-9-]+$ ]] || loom_error 'invalid agent id'
    loom_init
    runtime=$(loom_orca_ready) || loom_error 'the Orca CLI/runtime is not ready (orca status); nothing started'
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    agent=$want_agent
    [[ -n $agent ]] || agent=$(jq -r '.agent // "codex"' "$file")
    [[ $agent =~ ^[a-z0-9-]+$ ]] || loom_error 'invalid agent id'
    # Placement (#37): a declared compute host must exist in Orca and be
    # connected. Loom never falls back to the conductor's machine.
    hosts=$(jq -c '.compute // []' "$file")
    placement_args=()
    placement_host=''
    placement_selector=''
    if [[ $hosts != '[]' && $hosts != 'null' ]]; then
        # The first host Orca reports connected wins (#45), the same rule
        # verify uses; none connected = refuse, never the local machine.
        tried=()
        while IFS= read -r candidate; do
            rc=0
            loom_orca_host "$candidate" >/dev/null || rc=$?
            if [[ $rc == 0 ]]; then
                placement_host=$candidate
                break
            elif [[ $rc == 1 ]]; then
                tried+=("$candidate: not a known Orca host")
            else
                tried+=("$candidate: known to Orca but not connected")
            fi
        done < <(jq -r '.compute[]' "$file")
        if [[ -z $placement_host ]]; then
            loom_error "no compute host is connected in Orca ($(IFS=';'; echo "${tried[*]}")); connect one in Orca first"
        fi
        placement_selector=$(jq -r '.compute_selector // empty' "$file" 2>/dev/null || :)
        if [[ -n $placement_selector ]]; then
            read -r -a placement_args <<< "$placement_selector"
        else
            placement_args=(--on "$placement_host")
        fi
    fi
    # The repo is named as it exists on the worker server (#47); the
    # conductor's checkout path means nothing on another host.
    repo_sel="path:$(jq -r '.checkout' "$file")"
    if [[ -n $placement_host ]]; then
        project="github:$(jq -r '.repo' "$file" | tr '[:upper:]' '[:lower:]')"
        rpath=$(loom_orca project setups --environment "$placement_host" --json 2>/dev/null |
            jq -r --arg p "$project" '[.result.setups[]? | select((.projectId | ascii_downcase) == $p and .hostId == "local" and .setupState == "ready") | .path][0] // empty' 2>/dev/null) || rpath=''
        [[ -n $rpath ]] || loom_error "$(jq -r '.repo' "$file") has no ready Orca project on $placement_host; add it there (orca project setup-existing-folder --environment $placement_host --host local --project $project --path <clone>) and start again"
        rbase=$(jq -r '.base_sha' "$file")
        if ! loom_ws "$placement_host" "$rpath" git cat-file -e "$rbase^{commit}" 2>/dev/null; then
            loom_ws "$placement_host" "$rpath" git fetch -q origin 2>/dev/null || :
            loom_ws "$placement_host" "$rpath" git cat-file -e "$rbase^{commit}" 2>/dev/null ||
                loom_error "base ${rbase:0:7} is not in $placement_host:$rpath, even after a fetch"
        fi
        repo_sel="path:$rpath"
    fi
    ws_host=$placement_host
    loom_lock
    file=$(loom_record "$id")
    [[ $(jq -r '.executor.state' "$file") == pending ]] || loom_error "$id is not pending (state: $(jq -r '.executor.state' "$file"))"
    loom_no_open_sibling "$file"
    loom_write "$file" '.executor.state = "starting"'
    loom_unlock
    checkout=$(jq -r '.checkout' "$file")
    base=$(jq -r '.base_sha' "$file")
    ticket=$(jq -r '.ticket' "$file")
    repo=$(jq -r '.repo' "$file")
    spec="$LOOM_STATE/$id.spec.md"
    {
        printf 'You are a loom worker for assignment %s. Orca created this workspace for you; work only inside it.\n' "$id"
        printf 'The mandate below is complete. End your turn by appending one state line to REPORT.md at the root of this workspace, exactly as described. Never run git add, git commit or git push: loom commits your work when you report.\n\n'
        cat "$LOOM_STATE/$id.WORK.md"
    } > "$spec"
    receipt="$LOOM_STATE/$id.orca-start.receipt"
    extra=()
    model=$(jq -r '.model // empty' "$file")
    effort=$(jq -r '.effort // empty' "$file")
    timeout=$(jq -r '.start_timeout_ms // empty' "$file")
    [[ -z $model ]] || extra+=(--model "$model")
    [[ -z $effort ]] || extra+=(--effort "$effort")
    [[ -z $timeout ]] || extra+=(--timeout-ms "$timeout")
    worker_name=$(jq -r --arg id "$id" '.worker_name // $id' "$file")
    rc=0
    loom_orca orchestration worker-start --spec-file "$spec" --worktree new-top-level \
        --repo "$repo_sel" --name "$worker_name" --base-branch "$base" --setup skip \
        --agent "$agent" --task-title "loom $id" --display-name "loom $id" \
        --comment "$repo#$ticket" ${placement_args[@]+"${placement_args[@]}"} ${extra[@]+"${extra[@]}"} \
        --json > "$receipt" 2>&1 || rc=$?
    dispatch=$(receipt_get "$receipt" dispatchId dispatch_id) || dispatch=''
    # Gap #29: a real receipt has result.workspace = "<repo-id>::<path>", not worktree.path.
    # Split on the last "::". A value with no separator is not a path.
    workspace=$(receipt_get "$receipt" workspace) || workspace=''
    workdir=''
    if [[ $workspace == *::* ]]; then workdir=${workspace##*::}; fi
    if [[ -z $workdir ]] || ! loom_ws "$ws_host" "$workdir" true 2>/dev/null; then
        workdir=$(receipt_get "$receipt" worktreePath worktree_path) ||
            workdir=$(jq -r '[.. | objects | .worktree? | objects | .path? | strings] | first // empty' "$receipt" 2>/dev/null) || workdir=''
    fi
    if [[ -z $workdir ]] || ! loom_ws "$ws_host" "$workdir" true 2>/dev/null; then
        workdir=$(loom_orca worktree show --worktree "name:$worker_name" --json 2>/dev/null | jq -r '[.. | objects | .path? | select(type == "string")] | first // empty') || workdir=''
    fi
    loom_lock
    file=$(loom_record "$id")
    if [[ $rc != 0 || -z $dispatch || -z $workdir ]] || ! loom_ws "$ws_host" "$workdir" true 2>/dev/null; then
        # Orca: if worker-start fails, do not rerun it. Loom records and stops.
        # Gap #50: keep Orca's dispatch id (outcome_unknown has one) so abandon can follow it.
        loom_write "$file" '.executor.state = "failed_start" | .executor.receipt = $r | .executor.dispatch = (if $d == "" then null else $d end)' \
            --arg r "${receipt##*/}" --arg d "$dispatch"
        loom_append "$file" failed "orca worker-start did not yield a worker (exit $rc, dispatch '${dispatch:-none}', workspace '${workdir:-none}'): see ${receipt##*/}"
        loom_unlock
        printf '%s failed_start (exit %s): see %s\n' "$id" "$rc" "$receipt" >&2
        exit 1
    fi
    # Keep loom's files out of the consumer's commits (worktrees share info/exclude).
    loom_exclude "$workdir" "$ws_host"
    loom_ws "$ws_host" "$workdir" bash -c 'cat > WORK.md' < "$LOOM_STATE/$id.WORK.md"
    branch=$(loom_ws "$ws_host" "$workdir" git branch --show-current)
    head=$(loom_ws "$ws_host" "$workdir" git rev-parse HEAD)
    kept=false
    jq -e '[.. | objects | .keptOpen? | booleans] | any' "$receipt" >/dev/null && kept=true
    loom_write "$file" '
      .workdir = $w | .ws_host = (if $wh == "" then null else $wh end) | .branch = $b | .launched_at = (now | todateiso8601) | .report_offset = 0 |
      .executor += {state: "running", dispatch: $d, runtime: $rt, agent: $a, receipt: $r,
                    task: $t, run: $run, kept_open: $kept,
                    placement: (if $ph == "" then null else {host: $ph, selector: $sel} end)}' \
        --arg w "$workdir" --arg b "$branch" --arg d "$dispatch" --arg rt "$runtime" --arg a "$agent" \
        --arg r "${receipt##*/}" --arg t "$(receipt_get "$receipt" taskId task_id || :)" \
        --arg run "$(receipt_get "$receipt" runId run_id || :)" --argjson kept "$kept" \
        --arg ph "$placement_host" --arg sel "$placement_selector" --arg wh "$ws_host"
    loom_unlock
    # Attach the ticket to the workspace. Not fatal: the worker is already up.
    loom_orca reference add --worktree "path:$workdir" \
        --url "https://github.com/$repo/issues/$ticket" --json >/dev/null 2>&1 ||
        printf 'loom: warning: could not attach the ticket reference to %s\n' "$workdir" >&2
    printf '%s started via orca: dispatch %s, agent %s, workspace %s (branch %s)%s\n' \
        "$id" "$dispatch" "$agent" "$workdir" "$branch" "${placement_host:+ on $placement_host}"
    [[ $head == "$base" ]] || printf 'loom: warning: workspace HEAD %s is not the recorded base %s\n' "${head:0:7}" "${base:0:7}" >&2
    ;;

harvest)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca && $(jq -r '.executor.state' "$file") == running ]] || loom_error "$id has no running Orca worker to harvest"
    dispatch=$(jq -r '.executor.dispatch' "$file")
    loom_lock
    file=$(loom_record "$id")
    [[ $(jq -r '.executor.state' "$file") == running && $(jq -r '.executor.dispatch' "$file") == "$dispatch" ]] ||
        loom_error 'assignment changed before harvest; retry'
    [[ $(jq -r '.executor.continuation_pending // false' "$file") == false ]] ||
        loom_error 'send outcome unresolved; reconcile its follow-up before harvest'
    show=$(new_receipt show)
    loom_orca orchestration worker-show --dispatch "$dispatch" --full --json > "$show" 2>&1 ||
        loom_error "worker-show failed; nothing harvested: see ${show##*/}"
    [[ $(dispatch_state "$show" "$dispatch") == settled ]] ||
        loom_error "dispatch $dispatch is not positively completed; nothing harvested: see ${show##*/}"
    state=$(loom_harvest "$file" 'worker_done_without_report (orca)')
    terminal=$(worker_view "$show" | jq -r '.terminal // empty')
    loom_write "$file" '.executor.state = "settled" | .executor.settled_at = (now | todateiso8601) |
        (if $terminal != "" then .executor.terminal_state = $terminal else . end) |
        if $terminal == "retained" then .executor.kept_open = true
        elif $terminal == "released" then .executor.kept_open = false | .executor.released = true
        else . end' --arg terminal "$terminal"
    loom_unlock
    printf '%s %s (harvested from orca dispatch %s)\n' "$id" "$state" "$dispatch"
    ;;

stop)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca && $(jq -r '.executor.state' "$file") == running ]] || loom_error "$id has no running Orca worker to stop"
    dispatch=$(jq -r '.executor.dispatch' "$file")
    receipt="$LOOM_STATE/$id.orca-stop.receipt"
    rc=0
    loom_orca orchestration worker-stop --dispatch "$dispatch" --json > "$receipt" 2>&1 || rc=$?
    # Claim a stop only when Orca confirmed one (Orca: stop_unknown proves nothing).
    if [[ $rc != 0 ]] || grep -q 'stop_unknown' "$receipt"; then
        printf '%s: orca could not confirm the stop (exit %s); nothing recorded. See %s, then orca orchestration worker-show --dispatch %s\n' "$id" "$rc" "$receipt" "$dispatch" >&2
        exit 1
    fi
    loom_lock
    file=$(loom_record "$id")
    [[ $(jq -r '.executor.dispatch' "$file") == "$dispatch" && $(jq -r '.executor.state' "$file") == running ]] ||
        loom_error 'assignment changed before recording stop; inspect its dispatch'
    terminal=release_unknown
    show=$(new_receipt show)
    if loom_orca orchestration worker-show --dispatch "$dispatch" --full --json > "$show" 2>&1; then
        terminal=$(worker_view "$show" | jq -er --arg d "$dispatch" '
            select(.dispatch == $d) | .terminal |
            select(IN("active","reclaimable","retained","release_pending","release_unknown","released"))') || terminal=release_unknown
    fi
    loom_harvest "$file" 'stopped via orca by the conductor' >/dev/null
    if [[ $(jq -r '.reports[-1].fact' "$file") != 'stopped via orca by the conductor' ]]; then
        loom_append "$file" failed 'stopped via orca by the conductor'
    fi
    loom_write "$file" '.executor.state = "settled" | .executor.stopped_dispatch = $d |
        .executor.terminal_state = $terminal | .executor.released = ($terminal == "released") |
        .executor.kept_open = ($terminal == "retained")' --arg d "$dispatch" --arg terminal "$terminal"
    loom_unlock
    printf '%s stopped via orca (dispatch %s)\n' "$id" "$dispatch"
    ;;

abandon)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    xstate=$(jq -r '.executor.state' "$file")
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    # Gap #50: a failed start with a dispatch may hold Orca resources; ask Orca first.
    [[ $xstate == running || ( $xstate == failed_start && -n $dispatch ) ]] ||
        loom_error "$id has no running Orca worker or failed start with a dispatch to abandon"
    receipt="$LOOM_STATE/$id.orca-abandon.receipt"
    if [[ $xstate == failed_start ]]; then
        show="$LOOM_STATE/$id.orca-show.receipt"
        if ! loom_orca orchestration worker-show --dispatch "$dispatch" --json > "$show" 2>&1; then
            grep -q 'dispatch_not_found' "$show" || loom_error "worker-show failed for $dispatch; nothing recorded: see ${show##*/}"
            loom_lock
            file=$(loom_record "$id")
            loom_append "$file" failed "owner_fenced (failed start; Orca no longer knows dispatch $dispatch)"
            loom_write "$file" '.executor.state = "abandoned"'
            loom_unlock
            printf '%s abandoned: Orca no longer knows dispatch %s; nothing to fence\n' "$id" "$dispatch"
            exit 0
        fi
    fi
    rc=0
    loom_orca orchestration worker-abandon --dispatch "$dispatch" --json > "$receipt" 2>&1 || rc=$?
    [[ $rc == 0 ]] || { printf '%s: orca refused the abandon (exit %s): see %s\n' "$id" "$rc" "$receipt" >&2; exit 1; }
    loom_lock
    file=$(loom_record "$id")
    # Fencing, not a stop: never record a stopped state from an abandon.
    loom_append "$file" failed 'owner_fenced (abandoned; Orca did not claim the process stopped)'
    loom_write "$file" '.executor.state = "abandoned"'
    loom_unlock
    printf '%s abandoned via orca (dispatch %s); no stop claimed\n' "$id" "$dispatch"
    ;;

keep-open)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    loom_lock
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    [[ -n $dispatch ]] || loom_error "$id has no Orca dispatch"
    [[ $(jq -r '.executor.released // false' "$file") == false ]] || loom_error "$id already released"
    receipt="$LOOM_STATE/$id.orca-keep-open.receipt"
    rc=0
    loom_orca orchestration worker-keep-open --dispatch "$dispatch" --json > "$receipt" 2>&1 || rc=$?
    [[ $rc == 0 ]] || { printf '%s: orca refused keep-open (exit %s): see %s\n' "$id" "$rc" "$receipt" >&2; exit 1; }
    loom_write "$file" '.executor.kept_open = true'
    loom_unlock
    printf '%s kept open via orca (dispatch %s)\n' "$id" "$dispatch"
    ;;

show)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    file=$(loom_record "$id")
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    [[ -n $dispatch ]] || loom_error "$id has no Orca dispatch"
    receipt=$(new_receipt show)
    orca_call "$receipt" orchestration worker-show --dispatch "$dispatch" --full --json ||
        { printf '%s: worker-show failed: see %s\n' "$id" "${receipt##*/}" >&2; exit 1; }
    state=$(dispatch_state "$receipt" "$dispatch")
    printf '%s show: %s (dispatch %s)\n' "$id" "$state" "$dispatch"
    ;;

read)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    file=$(loom_record "$id")
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    [[ -n $dispatch ]] || loom_error "$id has no Orca dispatch"
    mkdir -p "$LOOM_STATE/$id.evidence"
    out="$LOOM_STATE/$id.evidence/orca-transcript.txt"
    if loom_orca orchestration worker-read --dispatch "$dispatch" --source auto --json > "$out" 2>/dev/null; then
        printf '%s read: %s\n' "$id" "${out##*/}"
    else
        printf '%s: worker-read failed: see %s\n' "$id" "${out##*/}" >&2
        exit 1
    fi
    ;;

list)
    run=''
    if [[ $# == 2 && $1 == --run ]]; then run=$2; elif [[ $# != 0 ]]; then loom_error "$usage"; fi
    args=(--json)
    [[ -z $run ]] || args=(--run "$run" --json)
    loom_orca orchestration worker-list "${args[@]}" | jq -r '
      [.. | objects | select(has("dispatchId")) |
       [.dispatchId, (.terminalState // .state // .status // "unknown"), (.agent // ""), (.name // "")] | @tsv] | .[]' 2>/dev/null || :
    ;;

request)
    if [[ $# == 2 && $1 == --request ]]; then set -- "$2"; fi
    [[ $# == 1 ]] || loom_error "$usage"
    loom_orca orchestration request-show --request "$1" --json
    ;;

peek)
    [[ $# == 0 ]] || loom_error "$usage"
    loom_orca orchestration check --peek --json
    ;;

inbox)
    [[ $# == 0 ]] || loom_error "$usage"
    loom_orca orchestration inbox --json
    ;;

send)
    [[ $# -ge 3 && $2 == --subject ]] || loom_error "$usage"
    id=$1; subject=$3; shift 3
    body=''
    if [[ $# == 2 && $1 == --body ]]; then body=$2; elif [[ $# != 0 ]]; then loom_error "$usage"; fi
    loom_id "$id"
    loom_init
    loom_lock
    # Older callers pass an Orca dispatch ID. Resolve it inside the lock;
    # never send untracked work or choose between duplicate assignment owners.
    if [[ ! -e $LOOM_STATE/$id.json ]]; then
        matches=()
        for candidate in "$LOOM_STATE/"*.json; do
            [[ -f $candidate && ! -L $candidate ]] || continue
            if jq -e --arg d "$id" '.executor.kind == "orca" and .executor.dispatch == $d' "$candidate" >/dev/null; then
                matches+=("${candidate##*/}")
            fi
        done
        [[ ${#matches[@]} == 1 ]] || loom_error 'send target is not one unambiguous stored assignment or dispatch'
        id=${matches[0]%.json}
        loom_id "$id"
    fi
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    xstate=$(jq -r '.executor.state' "$file")
    [[ $xstate == running || $xstate == settled ]] || loom_error "$id cannot receive continuation in $xstate"
    [[ $(jq -r '.executor.continuation_pending // false' "$file") == false ]] ||
        loom_error 'previous send unresolved; reconcile before sending again'
    dispatch=$(jq -r '.executor.dispatch' "$file")
    if jq -e '.executor.terminal_state | IN("release_pending","release_unknown")' "$file" >/dev/null; then
        loom_error "$id has an unresolved terminal release; retry loom release $id before sending"
    fi
    # A continuation stays on the recorded remote workspace; never resume a
    # local worker when the assignment declares remote compute.
    jq -e '(.compute // []) as $hosts | ($hosts | length) == 0 or
        (.ws_host as $h | $h != null and ($hosts | index($h)) != null)' "$file" >/dev/null ||
        loom_error 'recorded worker is not on configured compute; no local continuation'
    # Record the boundary before delivery: the worker can append immediately.
    boundary=$(loom_report_boundary "$file")
    receipt=$(new_receipt send)
    loom_write "$file" '.executor.continuation_pending = true | .executor.send_boundary = $n | .executor.send_receipt = $r' \
        --argjson n "$boundary" --arg r "${receipt##*/}"
    loom_orca orchestration send --to "dispatch:$dispatch" --subject "$subject" --body "$body" --json > "$receipt" 2>&1 ||
        loom_error "send outcome unresolved; do not resend; reconcile after inspection: see ${receipt##*/}"
    jq -e '.ok == true' "$receipt" >/dev/null || loom_error "send not confirmed: see ${receipt##*/}"
    next=$(jq -r '.result.dispatchId // empty' "$receipt")
    if [[ -n $next && $next != "$dispatch" ]]; then
        [[ $(jq -r '.result.followUpOf // empty' "$receipt") == "$dispatch" ]] ||
            loom_error "send has no matching follow-up parent: see ${receipt##*/}"
        # Reconcile performs the same exact identity checks as recovery.
        loom_unlock
        bash "${BASH_SOURCE[0]}" reconcile "$id" --dispatch "$next" >/dev/null
    elif [[ $xstate == running ]] && jq -e '(.result.delivery? == null) and
        ((.result.messageId | type == "string") or (.result.message.id | type == "string"))' "$receipt" >/dev/null; then
        loom_write "$file" 'del(.executor.continuation_pending, .executor.send_boundary)'
        loom_unlock
    else
        loom_error "unrecognized send receipt; reconcile before harvest: see ${receipt##*/}"
    fi
    cat "$receipt"
    ;;

reconcile)
    [[ $# == 3 && $2 == --dispatch ]] || loom_error "$usage"
    id=$1; next=$3
    loom_id "$id"; loom_id "$next"
    loom_init
    loom_lock
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    [[ $(jq -r '.executor.state' "$file") =~ ^(running|settled)$ ]] || loom_error 'assignment cannot be reconciled in this state'
    dispatch=$(jq -r '.executor.dispatch' "$file")
    receipt=$(new_receipt reconcile)
    loom_orca orchestration worker-show --dispatch "$next" --full --json > "$receipt" 2>&1 ||
        loom_error "cannot verify follow-up: see ${receipt##*/}"
    child=$(worker_view "$receipt") || loom_error 'invalid follow-up receipt'
    [[ $(jq -r '.dispatch' <<< "$child") == "$next" ]] || loom_error 'follow-up dispatch mismatch'
    if [[ $next == "$dispatch" ]]; then
        [[ $(jq -r '.executor.continuation_pending // false' "$file") == false ]] ||
            loom_error 'an old dispatch cannot resolve an uncertain send; verify the follow-up identity'
        loom_unlock
        printf '%s already tracks dispatch %s\n' "$id" "$next"
        exit 0
    fi
    # Delivery receipts preserve ancestry even when worker-show omits it.
    # Only the pending send's exact child/parent pair may repair this link;
    # all task, run and workspace validation below still uses worker-show.
    send_receipt=$(jq -r '.executor.send_receipt // empty' "$file")
    if [[ $(jq -r '.executor.continuation_pending // false' "$file") == true &&
          $send_receipt == "$id.orca-send.receipt"* && $send_receipt != */* &&
          -f $LOOM_STATE/$send_receipt && ! -L $LOOM_STATE/$send_receipt ]]; then
        if jq -e --arg d "$next" --arg p "$dispatch" '
            .ok == true and .result.dispatchId == $d and .result.followUpOf == $p
        ' "$LOOM_STATE/$send_receipt" >/dev/null 2>&1; then
            child=$(jq --arg p "$dispatch" '.parent = $p' <<< "$child")
        fi
    fi
    original=$child
    seen=" $next "
    for ((depth=0; depth<16; depth++)); do
        parent=$(jq -r '.parent // empty' <<< "$child")
        [[ -n $parent && $seen != *" $parent "* ]] || loom_error 'missing or cyclic follow-up ancestry'
        loom_id "$parent"
        show=$(new_receipt ancestor)
        loom_orca orchestration worker-show --dispatch "$parent" --full --json > "$show" 2>&1 ||
            loom_error "cannot verify ancestor: see ${show##*/}"
        ancestor=$(worker_view "$show") || loom_error 'invalid ancestor receipt'
        [[ $(jq -r '.dispatch' <<< "$ancestor") == "$parent" ]] || loom_error 'ancestor dispatch mismatch'
        followup_link "$ancestor" "$child" || loom_error 'follow-up task/run/workspace chain mismatch'
        if [[ $parent == "$dispatch" ]]; then break; fi
        seen+="$parent "
        child=$ancestor
    done
    [[ $parent == "$dispatch" ]] || loom_error 'follow-up chain exceeds 16 links'
    [[ $(jq -r '.executor.task' "$file") == "$(jq -r '.task' <<< "$ancestor")" &&
       $(jq -r '.executor.run' "$file") == "$(jq -r '.run' <<< "$ancestor")" &&
       $(jq -r '.workspace' <<< "$ancestor") == *"::$(jq -r '.workdir' "$file")" ]] ||
        loom_error 'ancestor does not belong to this assignment'
    boundary=$(jq -r '.executor.send_boundary // empty' "$file")
    [[ -n $boundary ]] || boundary=$(loom_report_boundary "$file")
    adopt_followup "$file" "$original" "$receipt" "$boundary"
    loom_write "$file" 'del(.executor.continuation_pending, .executor.send_boundary)'
    loom_unlock
    printf '%s tracks follow-up dispatch %s; harvest still requires positive completion\n' "$id" "$next"
    ;;

ask)
    [[ $# == 3 && $2 == --question ]] || loom_error "$usage"
    loom_id "$1"
    loom_init
    file=$(loom_record "$1")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$1 is not an Orca assignment"
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    [[ -n $dispatch ]] || loom_error "$1 has no Orca dispatch"
    loom_orca orchestration ask --to "dispatch:$dispatch" --question "$3" --json
    ;;

reply)
    [[ $# == 4 && $1 == --id && $3 == --body ]] || loom_error "$usage"
    loom_orca orchestration reply --id "$2" --body "$4" --json
    ;;

gate)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        create) [[ $# -ge 4 && $1 == --task && $3 == --question ]] || loom_error "$usage"
                loom_orca orchestration gate-create --task "$2" --question "$4" --json ;;
        resolve) [[ $# == 4 && $1 == --id && $3 == --resolution ]] || loom_error "$usage"
                 loom_orca orchestration gate-resolve --id "$2" --resolution "$4" --json ;;
        list) loom_orca orchestration gate-list --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

task)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        create) [[ $# -ge 2 && $1 == --spec ]] || loom_error "$usage"
                spec=$2
                loom_orca orchestration task-create --spec "$spec" --json ;;
        update) [[ $# -ge 4 && $1 == --id && $3 == --status ]] || loom_error "$usage"
                loom_orca orchestration task-update --id "$2" --status "$4" --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

run)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        create) [[ $# == 2 && $1 == --objective ]] || loom_error "$usage"
                loom_orca orchestration run-create --objective "$2" --json ;;
        use) [[ $# == 2 && $1 == --id ]] || loom_error "$usage"
             loom_orca orchestration run-use --id "$2" --json ;;
        current) loom_orca orchestration run-current --json ;;
        show) [[ $# == 2 && $1 == --id ]] || loom_error "$usage"
              loom_orca orchestration run-show --id "$2" --json ;;
        list) loom_orca orchestration run-list --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

reference)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        add) [[ $# == 4 && $1 == --worktree && $3 == --url ]] || loom_error "$usage"
             loom_orca reference add --worktree "$2" --url "$4" --json ;;
        find) [[ $# == 2 && $1 == --url ]] || loom_error "$usage"
              loom_orca reference find --url "$2" --json ;;
        list) [[ $# == 2 && $1 == --worktree ]] || loom_error "$usage"
              loom_orca reference list --worktree "$2" --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

worktree)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        rm) [[ $# -ge 2 && $1 == --worktree ]] || loom_error "$usage"
            sel=$2; shift 2
            extra=()
            [[ $# == 0 || ( $# == 1 && $1 == --delete-branch ) ]] || loom_error "$usage"
            [[ $# == 0 ]] || extra=(--delete-branch)
            loom_orca worktree rm --worktree "$sel" ${extra[@]+"${extra[@]}"} --json ;;
        ps) loom_orca worktree ps --json ;;
        list) loom_orca worktree list --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

repo)
    [[ $# == 2 && $1 == --path ]] || loom_error "$usage"
    loom_orca repo show --repo "path:$2" --json
    ;;

base-ref)
    [[ $# == 1 ]] || loom_error "$usage"
    checkout=${LOOM_REPO:-.}
    loom_orca repo set-base-ref --repo "path:$checkout" --ref "$1" --json
    ;;

automation)
    [[ $# -ge 1 ]] || loom_error "$usage"
    sub=$1; shift
    case $sub in
        create) loom_orca automations create "$@" --json ;;
        list) loom_orca automations list --json ;;
        run) [[ $# == 1 ]] || loom_error "$usage"; loom_orca automations run "$1" --json ;;
        remove) [[ $# == 1 ]] || loom_error "$usage"; loom_orca automations remove "$1" --json ;;
        *) loom_error "$usage" ;;
    esac
    ;;

release|discard)
    [[ $# == 1 ]] || loom_error "$usage"
    id=$1
    loom_id "$id"
    loom_init
    loom_lock
    file=$(loom_record "$id")
    [[ $(loom_executor "$file") == orca ]] || loom_error "$id is not an Orca assignment"
    [[ $(jq -r '.executor.continuation_pending // false' "$file") == false ]] || loom_error 'send outcome unresolved; reconcile before release'
    [[ $(jq -r '.executor.state' "$file") == settled ]] || loom_error "$id is not settled; release after harvest or a confirmed stop"
    absence=''
    if [[ $cmd == release ]]; then
        [[ $(jq -r '.collected_sha // empty' "$file") =~ ^[0-9a-f]{40}$ ]] || jq -e '.executor.stopped_dispatch != null and .executor.stopped_dispatch == .executor.dispatch' "$file" >/dev/null || loom_error "$id branch is not collected; release after collect"
    else
        # Explicit owner disposition, never inferred by collect or harvest.
        # Refuse even idle/disconnected terminals: any pane still visible in
        # this workspace keeps its reservation. An unavailable or partial list
        # is not absence proof. Preserve the workspace and all unsealed files.
        workdir=$(jq -er '.workdir | select(type == "string" and length > 0)' "$file")
        absence=$(new_receipt discard-terminals)
        loom_orca terminal list --worktree "path:$workdir" --json > "$absence" 2>&1 ||
            loom_error "cannot inspect workspace terminals; see ${absence##*/}"
        jq -e '.ok == true and .result.truncated == false and
            (.result.terminals | type == "array" and length == 0) and
            .result.totalCount == 0' "$absence" >/dev/null ||
            loom_error 'discard requires a complete empty Orca terminal list'
    fi
    [[ $(jq -r '.executor.released // false' "$file") == false ]] || loom_error "$id already released"
    dispatch=$(jq -r '.executor.dispatch // empty' "$file")
    [[ -n $dispatch ]] || loom_error "$id has no Orca dispatch to release"
    receipt="$LOOM_STATE/$id.orca-release.receipt"
    # A lost reply or interrupted call cannot free a worker slot.
    loom_write "$file" '.executor.terminal_state = "release_pending"'
    rc=0
    loom_orca orchestration worker-release --dispatch "$dispatch" --json > "$receipt" 2>&1 || rc=$?
    if [[ $rc != 0 ]]; then
        loom_error "$id release failed (exit $rc); see ${receipt##*/}"
    fi
    outcome=$(jq -er --arg d "$dispatch" 'select(.ok == true and .result.dispatchId == $d) |
        .result.state | select(type == "string")' "$receipt") || loom_error "$id release lacks a matching dispatch receipt"
    case $outcome in
        released|already_released) ;;
        retained|release_pending|release_unknown)
            loom_write "$file" '.executor.terminal_state = $state' --arg state "$outcome"
            loom_error "$id terminal is $outcome; its worker slot is still reserved" ;;
        *) loom_error "$id release outcome is unconfirmed; see ${receipt##*/}" ;;
    esac
    # shellcheck disable=SC2016
    loom_write "$file" '.executor.released = true | .executor.terminal_state = "released" | .executor.release_receipt = $r |
        if $cmd == "discard" then .executor.discarded = {dispatch: .executor.dispatch, at: (now | todateiso8601), terminal_receipt: $absence} else . end' \
        --arg r "${receipt##*/}" --arg cmd "$cmd" --arg absence "${absence##*/}"
    loom_unlock
    printf '%s released via orca (dispatch %s)\n' "$id" "$dispatch"
    ;;

*) loom_error "$usage" ;;
esac
