#!/usr/bin/env bash
# TT-654 (MCP server) test-data helpers.
# Source AFTER lib/_login.sh:
#   source "$(dirname "$0")/lib/_login.sh"
#   source "$(dirname "$0")/lib/_tt654.sh"
#
# TT-654 exposes Titan Time as an MCP server. Its tools (ListMyAssignments,
# GetMyWeek, SetWeekHours, SubmitWeek) operate on the SAME AssignmentEntry rows
# the timesheet page uses. Since TT-823, SubmitWeek takes only WeekStartDate and
# ConfirmWarnings (no ProjectName) and submits the WHOLE week through the same
# server-side flow as the page's Submit button (Main.SUB_Timesheet_SubmitWeek):
# lines with hours go to approval, blank lines close at 0 hours. So the data
# seeded here serves both the Playwright tests and MCP calls against the app.
#
# These helpers leave entries in DRAFT (Save Draft, never Submit). That matters:
# a submitted entry is no longer editable, so any seeded week that gets submitted
# is consumed and the seeder must be re-run for the next pass.
#
# Env:
#   TT654_PROJECT_CUSTOMER   default "E2E Customer Approval"  (ApprovalFromCustomer)
#   TT654_PROJECT_MANAGER    default "E2E Manager Approval"   (ApprovalFromManager)
#   TT654_PROJECT_LINEITEMS  default "E2E Line Items"         (NeedsLineItems)
#   TT654_CONSULTANT         default "e2e_consultant"
#   TT654_HOURS              default 8   (per weekday, Mon-Fri)
#
# The defaults are the dev/acceptance E2E fixtures. A local F5 database seeded
# from production-ish data will not have them — override the three project names
# to whatever that database actually contains.

TT654_PROJECT_CUSTOMER="${TT654_PROJECT_CUSTOMER:-E2E Customer Approval}"
TT654_PROJECT_MANAGER="${TT654_PROJECT_MANAGER:-E2E Manager Approval}"
TT654_PROJECT_LINEITEMS="${TT654_PROJECT_LINEITEMS:-E2E Line Items}"
TT654_CONSULTANT="${TT654_CONSULTANT:-e2e_consultant}"
TT654_HOURS="${TT654_HOURS:-8}"

TT654_ROWS=".mx-name-galAssignmentRows"

# The task panel helpers (open test, add-a-task, first-task prompt) — TT-788.
# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/_tasks.sh"

# Set by tt654_find_editable_row.
TT654_ORD=""
TT654_WEEK=""
TT654_WEEK_START=""

# tt654_dismiss_dialog — click the affirmative on any open Mendix popup.
# Mendix renders these as .mx-dialog / .mx-window, not [role=dialog]. Never
# clicks the close 'x' — on the submit chain that cancels the submit.
tt654_dismiss_dialog() {
  # Delegates to tt_clear_dialogs, which targets the LAST VISIBLE dialog. The
  # old body used document.querySelector and could click a stale hidden dialog,
  # stalling the submit chain silently. It also matched "close", which CANCELS
  # a blocking warning instead of confirming it.
  tt_clear_dialogs 8
}

# tt654_row_ordinal <project-substring>
# 1-based ordinal of the EDITABLE assignment row for <project-substring> on the
# week currently shown, or 0. Walks up from each Monday cell and stops as soon as
# the ancestor contains more than one day cell — that means we have left the row,
# so a project name belonging to a sibling row can never match.
#
# NeedsLineItems rows need a different editability test. On such a project the
# aggregate day cells are READ-ONLY by design — hours are entered on the task
# rows and rolled up — so the plain "is Monday editable?" check below can never
# match, and verify-tt654-a0/a3/a7 all failed with "no editable week ... found
# within 12 weeks" against a project the consultant is very much assigned to
# (verify-consultant-line-items passes on it).
#
# The slow path decides on btnAddTask, whose own visibility rule is
# $currentObject/_IsEditable. Its PRESENCE is the editability test, never its
# visibility:
#   * since TT-788 the task panel (cntRowTasks) is always rendered on a task row
#     and only collapses by class, so btnAddTask is in the DOM on every editable
#     task row, open or closed, and also while the row shows the "Add your first
#     task" prompt. Nothing needs toggling, so nothing is toggled.
#   * before TT-788 the panel was not rendered at all while collapsed, so the row
#     had to be expanded before btnAddTask could be looked for. That branch is
#     kept for a build without cntRowTasksBody.
# This answers "is the row editable", NOT "is the panel open" — use
# tt_task_panel_open / tt_task_add (lib/_tasks.sh) for that.
tt654_row_ordinal() {
  local proj="$1" ord

  # Fast path — a normal project row with an editable aggregate Monday cell.
  ord=$(playwright-cli eval "() => { const mons=[...document.querySelectorAll('$TT654_ROWS .mx-name-txtDayMon')]; const isTarget=(mon)=>{ let el=mon; for(let k=0;k<12;k++){ el=el.parentElement; if(!el) return false; if(el.querySelectorAll('.mx-name-txtDayMon').length!==1) return false; if((el.innerText||'').indexOf('$proj')>=0) return true; } return false; }; for(let n=0;n<mons.length;n++){ const inp=mons[n].querySelector('input'); if(isTarget(mons[n]) && inp && !inp.disabled && !inp.readOnly) return String(n+1); } return '0'; }" 2>/dev/null | sed -n '2p')
  ord="${ord%\"}"; ord="${ord#\"}"
  if [ -n "$ord" ] && [ "$ord" != "0" ]; then echo "$ord"; return 0; fi

  # Slow path — a line-items row. Locate it whether or not it is editable.
  # (txtDayMon is still in the DOM while the first-task prompt hides the day
  # cells — the prompt hides them with CSS, not with a visibility rule.)
  ord=$(playwright-cli eval "() => { const mons=[...document.querySelectorAll('$TT654_ROWS .mx-name-txtDayMon')]; for(let n=0;n<mons.length;n++){ let el=mons[n], row=null; for(let k=0;k<12;k++){ el=el.parentElement; if(!el) break; if(el.querySelectorAll('.mx-name-txtDayMon').length!==1) break; row=el; } if(!row) continue; if((row.innerText||'').indexOf('$proj')<0) continue; if(row.querySelector('.mx-name-btnLineItemsExpand, .mx-name-btnLineItemsCollapse, .mx-name-btnAddTask, .mx-name-cntRowTasks, .mx-name-galFirstTask')) return String(n+1); } return '0'; }" 2>/dev/null | sed -n '2p')
  ord="${ord%\"}"; ord="${ord#\"}"
  if [ -z "$ord" ] || [ "$ord" = "0" ]; then echo "0"; return 0; fi

  # Decide on btnAddTask's presence. 'yes'/'no' are final; 'closed' means a
  # pre-TT-788 build whose panel is collapsed and so renders nothing yet.
  local i r
  for i in 1 2 3; do
    r=$(playwright-cli eval "() => { const mons=[...document.querySelectorAll('$TT654_ROWS .mx-name-txtDayMon')]; const mon=mons[$ord - 1]; if(!mon) return 'nf'; let el=mon, row=null; for(let k=0;k<12;k++){ el=el.parentElement; if(!el) break; if(el.querySelectorAll('.mx-name-txtDayMon').length!==1) break; row=el; } if(!row) return 'nf'; if(row.querySelector('.mx-name-btnAddTask')) return 'yes'; if(row.querySelector('.mx-name-cntRowTasksBody')) return 'no'; return row.querySelector('.mx-name-cntRowTasks') ? 'no' : 'closed'; }" 2>/dev/null | _tt_eval_str)
    case "$r" in
      yes) echo "$ord"; return 0 ;;
      no|nf) echo "0"; return 0 ;;
    esac
    # Pre-TT-788 only: expand so the panel renders, then look again.
    playwright-cli eval "() => { const mons=[...document.querySelectorAll('$TT654_ROWS .mx-name-txtDayMon')]; const mon=mons[$ord - 1]; if(!mon) return 'nf'; let el=mon, row=null; for(let k=0;k<12;k++){ el=el.parentElement; if(!el) break; if(el.querySelectorAll('.mx-name-txtDayMon').length!==1) break; row=el; } if(!row) return 'nf'; const t=row.querySelector('.mx-name-btnLineItemsCollapse, .mx-name-btnLineItemsExpand'); if(t){ t.click(); return 'toggled'; } return 'notoggle'; }" >/dev/null 2>&1
    sleep 2
  done

  # Toggled open and still no Add Task -> the row is not editable (submitted).
  echo "0"
}

# tt654_week_start_iso [caption] — the Sunday of the week on screen, as yyyy-MM-dd.
# The MCP tools take WeekStartDate in exactly that format, so seeding and MCP
# calls can be pointed at the same week. Best-effort: returns "" when the week
# cannot be resolved, and callers report that rather than guessing.
#
# Pass the caption if you have already read it — tt654_find_editable_row has —
# because reading it again costs another ~2.6s node startup.
#
# THE CAPTION IS NOT PARSED HERE. It goes through tt_week_key (lib/_login.sh)
# first, which is the one place that knows every shape this suite meets. That
# matters because the shape has now changed twice: it once carried an explicit
# year, then dev rendered "E2E Aug 09 - Aug 15" without one (which returned ""
# and aborted verify-tt654-a4), and TT-745 made it "This week · Aug 9 – 15".
# Reaching into the caption from here is what made those regressions silent.
#
# The key's first token is the week's Sunday, but carries no year, so the year is
# whichever of last/this/next year puts that date on a SUNDAY — nearest-to-today
# alone is not enough, because "Jan 04" is ~5 months away in 2027 and ~7 in 2026
# yet only 2026 is a Sunday. The setDate snap-back is kept as a belt-and-braces
# guard for the case where no candidate year lands on a Sunday.
tt654_week_start_iso() {
  local cap key start iso
  if [ "$#" -ge 1 ]; then
    cap="$1"
  else
    cap="$(playwright-cli eval "() => String((document.querySelector('.mx-name-txtWeekRange')||{}).innerText||'').trim()" 2>/dev/null | sed -n '2p' | tr -d '"')"
  fi
  key="$(tt_week_key "$cap")"
  if [ -z "$key" ]; then
    echo ""
    return 0
  fi
  start="${key%% - *}"
  iso=$(playwright-cli eval "() => {
    const p=n=>String(n).padStart(2,'0');
    const iso=d=>{ d.setDate(d.getDate()-d.getDay()); return d.getFullYear()+'-'+p(d.getMonth()+1)+'-'+p(d.getDate()); };
    const now=new Date();
    const cands=[];
    for(const y of [now.getFullYear()-1, now.getFullYear(), now.getFullYear()+1]){
      const d=new Date('$start' + ', ' + y);
      if(!isNaN(d.getTime())) cands.push(d);
    }
    if(!cands.length) return '';
    const sundays=cands.filter(d=>d.getDay()===0);
    const pool=sundays.length?sundays:cands;
    pool.sort((a,b)=>Math.abs(a.getTime()-now.getTime())-Math.abs(b.getTime()-now.getTime()));
    return iso(pool[0]);
  }" 2>/dev/null | sed -n '2p')
  iso="${iso%\"}"; iso="${iso#\"}"
  echo "$iso"
}

# tt654_week_caption — the week-range caption of the timesheet page as it stands.
# Deliberately the RAW second line, quotes and all: TT654_WEEK has always been set
# from exactly this read, and specs print and compare that value, so this is a
# rename of an inline read rather than a change to what it returns.
tt654_week_caption() {
  playwright-cli eval "() => String((document.querySelector('.mx-name-txtWeekRange')||{}).innerText||'')" 2>/dev/null | sed -n '2p'
}

# How many weeks forward tt654_find_editable_row will look for an open week.
#
# THE SUITE ITSELF EATS THIS POOL, AND 12 WAS SMALLER THAN WHAT IT EATS.
# One weekly Submit submits EVERY assignment row on that week, so any spec that
# submits a week for a consultant closes that week for every project of theirs -
# and every seeding helper walks FORWARD FROM TODAY, so they consume the pool in
# order. Counting the specs that submit an e2e_consultant week before
# verify-tt692693-c4-lineitem-popup runs: 1 in 20-consultant, 7 in 30-approval,
# 1 in 40-hr, 4 in tt647, 7 in tt654, plus tt683-a0 on its seeding path - about
# 20, against a horizon of 12. c4 was red on runs 34885953025, 34899869829 and
# 34984196379 with "no editable week with a 'E2E Line Items' row found within 12
# weeks", while the specs that hunt EARLIER in the same run all passed. Rejections
# hand some weeks back, which is why it is ~20 and not exactly 21.
#
# 30 covers that with margin. The cost is only paid on the way to a failure -
# a caller that finds its week on step 3 still stops on step 3 - and a step is
# one click plus a 2s settle, so the worst case adds about 45s to a spec that
# was going to fail anyway. Raise it again if the count above grows; the census
# in the failure message says whether that is really what happened.
TT654_WEEK_HORIZON="${TT654_WEEK_HORIZON:-30}"

# tt654_find_editable_row <project-substring> [max-weeks]
# Steps forward from the current week until <project-substring> has an editable
# row. Sets TT654_ORD, TT654_WEEK, TT654_WEEK_START. Fails if none is found.
#
# On failure it prints a census, one character per week walked, so the next
# failure says WHICH of the two causes it hit without anyone re-running it:
#   -  no editable row for this project that week (not assigned, or the row is
#      gone) — points at the fixtures
#   R  the row is editable but the week's timesheet is already submitted (no
#      Save Draft) — points at the pool being consumed, as above
tt654_find_editable_row() {
  local proj="$1" max="${2:-$TT654_WEEK_HORIZON}" i ord census="" from="" to=""
  from="$(tt654_week_caption)"
  for i in $(seq 1 "$max"); do
    ord="$(tt654_row_ordinal "$proj")"
    # A row can report itself editable on a week whose TIMESHEET has already
    # been submitted — dev shows exactly that on "E2E Jul 26 - Aug 01"
    # (Manager row editable, but saveDraft/submit both absent). Seeding there
    # fails later at tt654_save_draft with "no Save Draft button on this week",
    # so require the week to still be open before accepting the row. Same guard
    # tt_consultant_submit_project_row uses.
    if [ -z "$ord" ] || [ "$ord" = "0" ]; then
      census="${census}-"
    elif ! playwright-cli eval "() => String(!!document.querySelector('.mx-name-btnSaveDraft'))" 2>/dev/null | grep -qiw true; then
      ord="0"
      census="${census}R"
    fi
    if [ -n "$ord" ] && [ "$ord" != "0" ]; then
      TT654_ORD="$ord"
      TT654_WEEK="$(tt654_week_caption)"
      # Hand the caption over rather than letting it be read a second time.
      TT654_WEEK_START="$(tt654_week_start_iso "$TT654_WEEK")"
      return 0
    fi
    playwright-cli click ".mx-name-btnWeekNext" >/dev/null 2>&1
    sleep 2
  done
  to="$(tt654_week_caption)"
  tt_fail "no editable week with a '$proj' row found within $max weeks (is $TT654_CONSULTANT assigned to it, and are earlier weeks already submitted?)
  walked ${from:-<unknown>} -> ${to:-<unknown>}, one character per week: $census
  ('-' = no editable '$proj' row that week, so look at the fixtures/assignment;
   'R' = the row was editable but the week is already submitted, so the weeks
   ahead of this spec have been consumed by the specs that run before it - raise
   TT654_WEEK_HORIZON, currently $TT654_WEEK_HORIZON)"
}

# tt654_fill_row <ordinal> [hours]
# Fills Mon-Fri on one row. Mendix decimal inputs only commit on a real focus
# change, so this clicks two other cells in the SAME row afterwards.
tt654_fill_row() {
  local ord="$1" hrs="${2:-$TT654_HOURS}" d
  for d in Mon Tues Wed Thurs Fri; do
    tt_fill_cell ":nth-match($TT654_ROWS .mx-name-txtDay${d} input, ${ord})" "$hrs"
  done
  tt_commit_focused
  sleep 1
}

# tt654_save_draft — persist without submitting, so the entry stays Draft.
tt654_save_draft() {
  playwright-cli eval "() => String(!!document.querySelector('.mx-name-btnSaveDraft'))" 2>/dev/null | grep -qiw true \
    || tt_fail "no Save Draft button on this week — cannot seed without submitting"
  playwright-cli click ".mx-name-btnSaveDraft" >/dev/null 2>&1
  sleep 3
  tt654_dismiss_dialog
}

# tt654_seed_draft <project-substring> [hours]
# Find an editable week for the project, fill Mon-Fri, Save Draft. Leaves the
# entry in Draft so both the page Submit button and the MCP SubmitWeek tool can
# still act on it. Echoes "<week-start-iso>|<week-caption>".
tt654_seed_draft() {
  local proj="$1" hrs="${2:-$TT654_HOURS}"
  tt654_find_editable_row "$proj"
  tt654_fill_row "$TT654_ORD" "$hrs"
  tt654_save_draft
  echo "${TT654_WEEK_START}|${TT654_WEEK}"
}

# tt654_add_task <row-ordinal> <task-name> [hours]
# Adds one line item with Mon-Fri hours to the $TT654_PROJECT_LINEITEMS row. Only
# meaningful on a NeedsLineItems project. Editing a cell commits the LineItem.
#
# The add goes through tt_task_add (lib/_tasks.sh), which handles all three
# states the row can be in since TT-788: the "Add your first task" prompt (no
# tasks yet — btnAddTask is hidden, btnAddFirstTask adds the task and opens the
# panel), a collapsed panel (opened first), and an open one. It used to decide
# "open" from btnAddTask having an offsetParent, which a collapsed TT-788 panel
# also satisfies (visibility:hidden keeps offsetParent), and then click a hidden
# button.
tt654_add_task() {
  local ord="$1" name="$2" hrs="${3:-$TT654_HOURS}" d idx
  tt_task_add "$TT654_PROJECT_LINEITEMS" >/dev/null \
    || tt_fail "could not add a task to the '$TT654_PROJECT_LINEITEMS' row (is it really a NeedsLineItems project, and is the week editable?)"
  tt654_dismiss_dialog

  idx=$(playwright-cli eval "() => String(document.querySelectorAll('$TT654_ROWS .mx-name-txtLineItemName input').length)" 2>/dev/null | sed -n '2p' | tr -d '"')
  [ -n "$idx" ] && [ "$idx" != "0" ] || tt_fail "Add Task did not create a task row"

  playwright-cli fill ":nth-match($TT654_ROWS .mx-name-txtLineItemName input, $idx)" "$name" >/dev/null 2>&1
  for d in Mon Tues Wed Thurs Fri; do
    playwright-cli fill ":nth-match($TT654_ROWS .mx-name-txtLine${d} input, $idx)" "$hrs" >/dev/null 2>&1
  done
  playwright-cli click ":nth-match($TT654_ROWS .mx-name-txtLineItemName input, $idx)" >/dev/null 2>&1
  sleep 2; tt654_dismiss_dialog

  # PROVE the name landed before moving on.
  #
  # Add Task COMMITS the LineItem immediately with an empty Name, and the name is
  # filled afterwards. That leaves a window in which an interrupted or silently
  # failed fill leaves an unnamed LineItem in shared data — and Main.LineItem.Name
  # is a required validation, so the WHOLE week then refuses to save, for every
  # project on it, not just this one.
  #
  # That is not hypothetical: a3 timed out mid-task and left one behind, after
  # which a2 and a5 reported "still editable after Submit" and the MCP SubmitWeek
  # returned "The timesheet could not be saved" — three tests failing on two
  # different submit paths, all pointing at a product bug that did not exist.
  #
  # The fill above is deliberately silenced (a strict-mode violation prints to
  # stderr), so a read-back is the only way to know it worked. Shared helper in
  # lib/_login.sh — the same guard is needed by every test that adds tasks.
  tt_assert_task_named "$TT654_ROWS" "$idx" "$name"

  echo "$idx"
}

# tt654_assert_no_unnamed_tasks — thin alias over the shared guard, bound to this
# suite's row selector. See lib/_login.sh for why it exists.
tt654_assert_no_unnamed_tasks() {
  tt_assert_no_unnamed_tasks "$TT654_ROWS"
}

# _tt654_row_readonly <ordinal> — true when that row's Monday cell is no longer editable.
_tt654_row_readonly() {
  playwright-cli eval "() => { const i=document.querySelectorAll('$TT654_ROWS .mx-name-txtDayMon input')[$1 - 1]; return String(i ? (i.disabled||i.readOnly) : false); }" 2>/dev/null | grep -qiw true
}

# _tt654_draft_count <project> — how many of this consultant's entries on <project>
# are still Draft, asked of the data layer rather than of the screen.
#
# WHY THE DATA LAYER. The gallery does not reliably re-render a row as read-only
# the moment its entry is submitted: a probe watched one row for 30 seconds after
# a submit that had already reached the server and the DOM never changed, while a
# second probe on the next week showed read-only within seconds. Submitting is a
# property of the ENTRY, not of how quickly a bound widget happens to repaint, so
# asking the objects is both the more truthful check and the stable one.
#
# Echoes a count, or ERR:<why>. Never guesses — a caller that cannot get a number
# must not treat that as a pass.
_tt654_draft_count() { tt_draft_count "$1" "$TT654_CONSULTANT"; }

# tt654_refetch_week — make the grid re-query the CURRENT week from the server.
#
# Stepping one week back and forward again re-runs the week's data source, which
# is the only reliable way to make the grid reflect a submit. A plain reload
# would also re-fetch, but the page opens on today's week, so it would silently
# move the assertion to a different week than the one under test.
#
# verify-tt654-a0 has always done this by hand to prove its draft persisted; the
# same need turned up in a2, so it lives here now.
# Kept as a name the tt654 steps already call; the implementation now lives in
# lib/_login.sh so every suite shares it.
tt654_refetch_week() { tt_refetch_week; }

# tt654_submit_row <ordinal> [project]
# Submits the week via the page's Submit button and clicks through the confirm
# chain ("Are you sure? yes", then possibly "Submit Anyway" for a current/future
# week or under 40h). Returns 0 if the entry was actually submitted.
#
# This is the Gate-3 regression for the TT-654 refactor: the button now calls
# Main.SUB_AssignmentEntry_Submit rather than holding the logic inline, so this
# proves the page path still submits end to end.
#
# Pass <project> whenever the caller knows it. Without it the only available
# check is the row's editability in the DOM, which is racy (see
# _tt654_draft_count); with it the submit is confirmed by the entry leaving
# Draft, which is what "submitted" actually means.
#
# Sets TT654_SUBMIT_DIAG to a one-line account of what was observed, so a caller
# reporting a failure can say WHY rather than guessing at a validation dialog.
tt654_submit_row() {
  local ord="$1" proj="${2:-}" i blocked="" before="" now=""
  TT654_SUBMIT_DIAG=""

  playwright-cli eval "() => String(!!document.querySelector('.mx-name-btnSubmit'))" 2>/dev/null | grep -qiw true \
    || tt_fail "no Submit button on this week"
  # Check BEFORE clicking: an unnamed line item anywhere on this week blocks the
  # save silently, and the resulting "row is still editable after Submit" reads as
  # a submit-path bug rather than as leftover debris.
  tt654_assert_no_unnamed_tasks

  if [ -n "$proj" ]; then
    before="$(_tt654_draft_count "$proj")"
    case "$before" in ''|*[!0-9]*) before="" ;; esac
  fi

  playwright-cli click ".mx-name-btnSubmit" >/dev/null 2>&1
  sleep 2
  # ONE dialog now, not two: the "Are you Sure?" step is gone and btnSubmit opens
  # the single confirm popup directly ("Submit Anyway" when the week warned, plain
  # "Submit" when it did not). The second dismiss below is kept deliberately — it
  # is a no-op when nothing is left, and still catches a stray dialog. A dialog
  # whose buttons match nothing leaves the submit parked, and tt_clear_dialogs
  # reports that through TT_DIALOG_BLOCKED — which this used to discard, turning a
  # nameable blocker into a silent timeout.
  tt654_dismiss_dialog || blocked="${TT_DIALOG_BLOCKED:-}"
  sleep 2
  tt654_dismiss_dialog || blocked="${blocked:-${TT_DIALOG_BLOCKED:-}}"

  for i in 1 2 3 4 5 6 7 8; do
    if _tt654_row_readonly "$ord"; then
      TT654_SUBMIT_DIAG="row went read-only"
      return 0
    fi
    if [ -n "$before" ]; then
      now="$(_tt654_draft_count "$proj")"
      case "$now" in
        ''|*[!0-9]*) ;;
        *) if [ "$now" -lt "$before" ]; then
             TT654_SUBMIT_DIAG="entry left Draft ($proj: $before -> $now) while the row still rendered as editable"
             return 0
           fi ;;
      esac
    fi
    sleep 4
  done

  if [ -n "$before" ]; then
    TT654_SUBMIT_DIAG="'$proj' Draft entries unchanged at $before"
  else
    TT654_SUBMIT_DIAG="row still editable (no project given, so the data layer was not consulted)"
  fi
  [ -n "$blocked" ] && TT654_SUBMIT_DIAG="$TT654_SUBMIT_DIAG; a dialog was left standing: $blocked"
  return 1
}

# ---------------------------------------------------------------------------
# MCP helpers
#
# The MCP tools are JSON-RPC over HTTP, not UI, so they would normally sit
# outside a Playwright suite. But the browser is already authenticated against
# the same origin the MCP server is mounted on, so it can call the endpoint
# directly with fetch() — which lets the suite cover the actual TT-654 feature
# rather than only its supporting UI.
#
# Each helper does a full handshake (initialize -> notifications/initialized ->
# call) so it is stateless and safe to call in any order. Responses come back as
# Streamable HTTP / SSE, i.e. "data: {json}", so the payload is extracted.
#
#   TT654_MCP_PATH   default "/titan-time/mcp" — the Path given to CreateMCPServer
#                    plus the "/mcp" suffix the module appends itself.
# ---------------------------------------------------------------------------

TT654_MCP_PATH="${TT654_MCP_PATH:-/titan-time/mcp}"

# KNOWN UNCOVERED — revoked tokens.
# Core.SUB_MCP_Authenticate resolves the bearer token with
#   retrieve Core.MCPToken where [Token = $TokenHash] [Revoked = false()]
# so a revoked token is supposed to stop working immediately. Nothing asserts
# that, and it cannot be asserted from here: Core.MCPToken/Revoked is only ever
# read — no page, microflow or MCP tool in the model sets it, so there is no way
# to revoke a token through the app and then prove the refusal.
#
# Do not paper over this with a test that flips nothing and passes. Either add a
# revoke control (a button on the consultant dashboard beside
# Core.ACT_MCPToken_Generate is the obvious place) and then assert here that a
# revoked token gets AUTHFAIL, or leave it documented as a known gap.

# _tt654_mcp_js <token> <rpc-method> <js-object-literal-params>
# Emits the JS for one full handshake + one RPC call. Params are a JS object
# LITERAL using single quotes (e.g. "{WeekStartDate:'2026-07-26'}") so the whole
# thing survives being embedded in a double-quoted shell string.
_tt654_mcp_js() {
  local tok="$1" method="$2" params="$3"
  cat <<JS
async () => {
  const url='$TT654_MCP_PATH', tok='$tok';
  const hdr=(sid)=>{ const h={'Content-Type':'application/json','Accept':'application/json, text/event-stream','Authorization':'Bearer '+tok}; if(sid) h['Mcp-Session-Id']=sid; return h; };
  const post=(body,sid)=>fetch(url,{method:'POST',headers:hdr(sid),body:JSON.stringify(body)});
  const init=await post({jsonrpc:'2.0',id:1,method:'initialize',params:{protocolVersion:'2025-03-26',capabilities:{},clientInfo:{name:'tt654-e2e',version:'1.0'}}});
  const sid=init.headers.get('Mcp-Session-Id');
  if(!sid && init.status===401) return 'AUTHFAIL';
  if(!sid) return 'NOSESSION:'+init.status;
  await post({jsonrpc:'2.0',method:'notifications/initialized'},sid);
  const r=await post({jsonrpc:'2.0',id:2,method:'$method',params:$params},sid);
  const raw=await r.text();
  if(r.status===401 || /"code"\\s*:\\s*401/.test(raw) || /Authentication failed/i.test(raw)) return 'AUTHFAIL';
  const m=raw.match(/data:\\s*(\\{[\\s\\S]*\\})/);
  let p; try { p = m ? JSON.parse(m[1]) : JSON.parse(raw); } catch(e) { return 'UNPARSED:'+raw.slice(0,200); }
  if(p && p.error) return 'RPCERROR:'+JSON.stringify(p.error).slice(0,200);
  if(p && p.result && p.result.content && p.result.content[0]) return String(p.result.content[0].text);
  if(p && p.result && p.result.tools) return p.result.tools.map(t=>t.name).join(',');
  return JSON.stringify(p && p.result ? p.result : p).slice(0,400);
}
JS
}

# tt654_mcp_call <token> <tool-name> <js-object-literal-args>
# Calls one MCP tool and echoes its text result. Special values:
#   AUTHFAIL     the token was rejected — at initialize (401, since the MCP server
#                refuses a session it cannot sign in) or on the call itself
#   NOSESSION:n  the endpoint did not return a session (wrong TT654_MCP_PATH?)
#   RPCERROR:..  the tool threw
tt654_mcp_call() {
  local tok="$1" name="$2" args="${3:-{\}}"
  playwright-cli eval "$(_tt654_mcp_js "$tok" "tools/call" "{name:'$name',arguments:$args}")" 2>/dev/null | _tt_eval_str | tr -d '\r'
}

# tt654_mcp_tools <token> — comma-separated tool names, or AUTHFAIL.
tt654_mcp_tools() {
  playwright-cli eval "$(_tt654_mcp_js "$1" "tools/list" "{}")" 2>/dev/null | _tt_eval_str | tr -d '\r'
}

# tt654_mint_token — mint an MCP token via the "Connect my agent" flow and echo the
# raw token. The stored value is hashed, so the copy-ready snippet this produces is
# the only place the token is ever readable.
#
# THE UI MOVED. This used to be one button on the dashboard
# (actionButtonGenerateMCPToken) that popped a message containing the token. That
# button no longer exists — on dev it returns a count of 0 while
# actionButtonConnectMyLLM returns 1. The flow is now:
#
#   dashboard: actionButtonConnectMyLLM   (caption "Connect my agent"; the widget
#                                          name kept its old LLM spelling)
#     -> modal "Connect my agent"
#          actionButtonGenerateToken2      mints the token
#          tabContainerClients             two tabs: Claude Code, Other
#          textAreaClaudeCode              holds a prompt to paste into Claude Code,
#                                          which tells it to write a .mcp.json whose
#                                          titan-time entry carries
#            "headers": { "Authorization": "Bearer <token>" }
#
# So the token is now parsed out of that snippet rather than read from a dialog.
# "Bearer" appears exactly once in it, so the first match below is the token;
# Core.UT_SUB_MCP_Connect_BuildSnippets_ClaudePromptHoldsServerEntry guards that.
# Driving the old button is what made verify-tt654-a1 time out and left a4/a5/a6
# asserting against an empty token — which surfaced as "AUTHFAIL" and
# "MCP rejected a freshly minted token", i.e. as if the server were broken. It is
# not: a token minted through this flow returns all seven tools from tools/list.
tt654_mint_token() {
  local tok
  if ! playwright-cli eval "() => String(!!document.querySelector('.mx-name-actionButtonConnectMyLLM'))" 2>/dev/null | grep -qiw true; then
    playwright-cli goto "$TT_BASE/" >/dev/null 2>&1
    sleep 3
  fi
  tt_wait_for ".mx-name-actionButtonConnectMyLLM" "Connect my agent button on the consultant dashboard"
  playwright-cli click ".mx-name-actionButtonConnectMyLLM" >/dev/null 2>&1

  tt_wait_for ".mx-name-actionButtonGenerateToken2" "Generate token button inside the Connect my agent modal"
  playwright-cli click ".mx-name-actionButtonGenerateToken2" >/dev/null 2>&1
  sleep 3

  # Match on "Bearer <token>" rather than a bare hex/UUID shape: the snippet also
  # contains the app URL, and a looser pattern can match part of that instead.
  tok="$(playwright-cli eval "() => { const ta=document.querySelector('.mx-name-textAreaClaudeCode textarea, .mx-name-textAreaClaudeCode input'); const v = ta ? (ta.value || ta.innerText || '') : ''; const m = v.match(/Bearer\\s+([A-Za-z0-9-]{20,})/); return m ? m[1] : ''; }" 2>/dev/null | _tt_eval_str)"

  tt654_close_connect_modal
  printf '%s\n' "$tok"
}

# tt654_close_connect_modal — dismiss the Connect my agent popup.
# It is a Mendix PAGE popup, not a message dialog, so tt654_dismiss_dialog (which
# hunts for OK/Close buttons in a message box) does not apply. Never press Escape
# here: on this app that closes the popup AND can drop the surrounding context.
tt654_close_connect_modal() {
  playwright-cli eval "() => { const m=[...document.querySelectorAll('.modal-content')].filter(d=>d.offsetParent!==null); const d=m[m.length-1]; if(!d) return 'none'; const b=[...d.querySelectorAll('.modal-header button, button.close')].filter(x=>x.offsetParent!==null); if(b.length){ b[0].click(); return 'closed'; } return 'nobutton'; }" >/dev/null 2>&1
  sleep 2
}
