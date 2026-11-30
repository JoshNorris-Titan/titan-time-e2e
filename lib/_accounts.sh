#!/usr/bin/env bash
# Shared helpers for driving Administration.Account_Overview as an administrator:
# find an account, read its Blocked/Active state, and SET ITS PASSWORD without
# knowing the current one. Source it from a *.test.sh after lib/_login.sh:
#
#   source "$TT_ROOT/lib/_login.sh"
#   source "$TT_ROOT/lib/_accounts.sh"
#
# Provides:
#   acct_admin_login <user> <pass>          sign in and assert the session is really theirs
#   acct_overview_open                      land on Account Overview with its list rendered
#   acct_filter <term>                      search, and wait until the list shows that search
#   acct_row <login>                        the list row for that EXACT login, or ''
#   acct_state <login>                      "Blocked=<b> Active=<a>" | ABSENT | ERR:<why>
#   acct_unblock <login>                    clear a failed-login lockout
#   acct_set_password <login> <newpass>     0 = set, 1 = mechanical failure, 2 = REFUSED
#   acct_self_change_password <login> <current> <new> [ready]
#                                           the same, signed in AS the account -- the only
#                                           change that restarts its 90-day forced reset
#   ACCT_LAST_ERROR                         why the last call returned non-zero
#
# WHY THIS IS A LIBRARY AND NOT PART OF A TEST
# --------------------------------------------
# Two callers need the same surface: manual-env/provision-accounts.sh (creating the
# manual_* logins) and password-refresh/ (keeping every test account's password from
# ageing into a forced reset). The surface is auto-named, stacks popups, and leaves stale
# copies of its forms in the DOM -- all three of which have already produced failures that
# looked like something else entirely. That knowledge belongs in one file.
#
# NOTE FOR WHOEVER FINISHES THE provision-accounts.sh REWORK: that script still carries
# its OWN copies of these primitives (accounts_open, form_field, fill_field, click_caption,
# validation_messages, account_state, open_edit_account, stage_account). They were being
# actively reworked on 2026-09-09 and were deliberately NOT touched here, so nothing
# collided mid-flight. Every function below is prefixed acct_ precisely so both can be
# sourced into one shell if that helps the convergence. When the rework settles, point
# provision-accounts.sh at these and delete its copies -- there should be one implementation.
#
# SELECTORS -- MEASURED LIVE ON DEV 2026-09-09, RE-MEASURED 2026-09-28
# ------------------------------------------------------------------------
# Admin Hub -> the "Accounts Overview" card is an AUTO-NAMED container (mx-name-container20
# today), so it is opened by its TEXT. Core.Account_Overview stopped being a Data grid 2
# on 2026-09-28 (the ST-17 table rebuild) and is now a hand-built list:
#
#   .mx-name-dvAccountOverviewSelection   the page's filter/sort holder
#   .mx-name-fltSearch input              "Search by name or login" -- matches FullName OR
#                                         Name, as a SUBSTRING, so it narrows and never
#                                         identifies: rows are then matched on txtRowLogin
#   .mx-name-hdrFullName                  sortable header; tt-sort-asc/-desc says its state
#   .mx-name-lstAccountOverview           the list (20 per page, "Load more" below)
#     .mx-name-cntAccountOverviewRow      one row
#       .mx-name-txtRowLogin              the login, exactly
#   a[aria-label="Edit Account"]          per row (auto-named actionButton3 underneath)
#   a[aria-label="Force Reset Password"]  per row  } NEVER CLICKED HERE. Forcing a reset is
#   a[aria-label="Delete Account"]        per row  } the problem, not the remedy.
#
# THE SEARCH BOX DOES NOT REFRESH THE LIST ON ITS OWN (measured on dev 2026-09-28): typing
# a login and tabbing away leaves the unfiltered rows on screen indefinitely. The list's
# data source re-runs only when something refreshes the holder -- a header click does. So
# acct_filter commits the search and then clicks the Full name header, and every read
# waits until each visible row actually matches the search before believing it.
#
# On the Edit Account form: .mx-name-btnChangePassword is "Change password" and
# .mx-name-btnSave is Save (both forms' fields were named in TT-815: txtFullName,
# txtUsername, txtEmail, ...). The dialog Change password opens has exactly two visible
# password boxes, labelled "New password" and "Confirm password", and THOSE are still
# auto-named (textBox3 and textBox1 today) -- which is why every field below is
# resolved by its form-group LABEL rather than by name.
#
# THE ADMIN NEVER NEEDS THE CURRENT PASSWORD. The dialog asks for a new one and a
# confirmation, nothing else. That is what makes a password round-trip possible at all,
# and it means a run that dies half way can be recovered simply by running again.

# ACCT_LAST_ERROR -- set by every function that returns non-zero, so a caller can build
# one report instead of interleaving its own message with whatever printed below.
ACCT_LAST_ERROR=""

acct_log() { echo "  [accounts] $*"; }
acct_ev()  { playwright-cli eval "$1" 2>/dev/null | _tt_eval_str; }

# acct_ev_num <js> -- an eval whose answer must be a number, retried if it comes back blank.
#
# A blank answer is not an answer: playwright-cli eval occasionally returns nothing at
# all, and treating that as fatal is how one hiccup aborted every remaining account on a
# six-account provisioning run. Ask again before concluding anything.
acct_ev_num() {
  local i r=""
  for i in 1 2 3 4; do
    r="$(acct_ev "$1")"
    case "$r" in
      ''|*[!0-9]*) sleep 2 ;;
      *) printf '%s' "$r"; return 0 ;;
    esac
  done
  printf '%s' "$r"
  return 1
}

# acct_admin_login <user> <pass> -- sign in as the administrator and land on the Admin Hub.
#
# Not a bare tt_login: it also PROVES the session belongs to that account. A cached
# session left behind by an earlier step authenticates instantly as somebody else, and
# every write below would then be attributed to them.
#
# TT_AUTH_CACHE=0 for the same reason the manual-env preflight refuses stored state:
# _tt_auth_try accepts a saved cookie on identity plus landing text WITHOUT
# re-authenticating, so a stale .auth/ entry would satisfy this whatever the password is.
acct_admin_login() {
  local user="$1" pass="$2" who
  TT_AUTH_CACHE=0 tt_login "$user" "Accounts Overview" "$pass"
  who="$(acct_ev "() => { try { return mx.session.userObject.jsonData.attributes.Name.value; } catch(e) { return ''; } }")"
  [ "$who" = "$user" ] \
    || tt_fail "expected to be signed in as '$user' but the session belongs to '${who:-unknown}' -- refusing to change passwords from someone else's session"
}

# acct_hub_card <text> -- go to the Admin Hub and open a card by its caption.
#
# By TEXT because the card containers are auto-named (container18, container20, ...) and
# renumber whenever a card is added. POLLS rather than sleeping a fixed amount: 4s was
# enough locally and not on Mendix Cloud, where it reported a missing card for a hub that
# had simply not finished rendering.
acct_hub_card() {
  local i r
  playwright-cli goto "$TT_BASE/" >/dev/null 2>&1
  for i in $(seq 1 15); do
    sleep 2
    r="$(acct_ev "() => { const el=[...document.querySelectorAll('*')].find(e=>e.offsetParent!==null && e.childElementCount===0 && (e.innerText||'').trim()==='$1'); if(!el) return 'NOTFOUND'; let t=el; for(let k=0;k<5&&t;k++){ if(getComputedStyle(t).cursor==='pointer') break; t=t.parentElement; } (t||el).click(); return 'ok'; }")"
    [ "$r" = "ok" ] && { sleep 5; return 0; }
  done
  ACCT_LAST_ERROR="the '$1' card never appeared on the Admin Hub (30s)"
  return 1
}

# acct_overview_open -- land on Account Overview with its search box rendered, from a
# FRESH page.
#
# It always re-navigates rather than short-circuiting when the list happens to be on
# screen, and that is the single most load-bearing line in this file. Opening these forms
# repeatedly leaves EARLIER COPIES in the DOM -- two complete sets of the account fields
# have been observed at once, with only the second live -- and a fill or a click that lands
# on a dead copy looks exactly like a form that has changed shape.
#
# A Mendix reload is NOT a substitute: reloading the client returns to the app's HOME
# page rather than the page that was open, so reload-then-check hunts for the accounts
# list on the Admin Hub and never finds it.
ACCT_SEARCH=".mx-name-dvAccountOverviewSelection .mx-name-fltSearch input"
acct_overview_open() {
  local i j
  for i in 1 2 3; do
    acct_hub_card "Accounts Overview" || continue
    # The card raised a runtime error once, on a session that had gone anonymous under
    # us. Clearing the dialog and trying again fixed it, so that is what happens here
    # rather than reporting a missing page.
    tt_clear_dialogs 4 >/dev/null 2>&1 || true
    for j in $(seq 1 12); do
      [ "$(acct_ev "() => String(!!document.querySelector('$ACCT_SEARCH') && !!document.querySelector('.mx-name-lstAccountOverview'))")" = "true" ] && return 0
      sleep 2
    done
    acct_log "(attempt $i: Account Overview did not render its search box and list; retrying)"
  done
  ACCT_LAST_ERROR="Account Overview never rendered its search box (.mx-name-fltSearch) and list (.mx-name-lstAccountOverview) after 3 attempts -- the page may be erroring (look for 'An error occurred' on screen), or the table was renamed"
  return 1
}

# acct_sort_state -- asc | desc | none, from the Full name header's dynamic class.
acct_sort_state() {
  acct_ev "() => { const h=document.querySelector('.mx-name-hdrFullName'); if(!h) return 'NOHDR'; const c=h.className+''; return /tt-sort-desc/.test(c)?'desc':(/tt-sort-asc/.test(c)?'asc':'none'); }"
}

# acct_list_settled <term> -- ROWS:<n> once every visible row's name or login contains
# <term> (which is what the app's search does), EMPTY when the list shows no rows, and
# STALE while any row on screen could not have come from that search.
acct_list_settled() {
  acct_ev "() => { const l=document.querySelector('.mx-name-lstAccountOverview'); if(!l) return 'NOLIST'; const t='$1'.toLowerCase(); const rows=[...l.querySelectorAll('.mx-name-cntAccountOverviewRow')]; if(!rows.length) return 'EMPTY'; const txt=(r,n)=>(((r.querySelector('.mx-name-'+n)||{}).innerText)||'').toLowerCase(); return rows.every(r=>txt(r,'txtRowLogin').indexOf(t)>=0 || txt(r,'txtRowFullName').indexOf(t)>=0) ? 'ROWS:'+rows.length : 'STALE'; }"
}

# acct_filter <term> -- search for <term> and wait until the list shows that search.
#
# Returns 0 once settled (including a settled EMPTY list), 1 if it never settles, with
# ACCT_LAST_ERROR saying why. The header click is what makes the search take effect --
# see SELECTORS above -- and it is clicked until the sort is back to ascending, which is
# where the page opens, so the row ORDER a caller sees is the page's default.
acct_filter() {
  local term="$1" before after i n r="" empties=0
  playwright-cli fill "$ACCT_SEARCH" "$term" >/dev/null 2>&1
  tt_commit_focused
  for n in 1 2 3; do
    before="$(acct_sort_state)"
    playwright-cli click ".mx-name-hdrFullName" >/dev/null 2>&1
    for i in $(seq 1 10); do
      after="$(acct_sort_state)"
      [ "$after" != "$before" ] && break
      sleep 1
    done
    if [ "$after" = "$before" ]; then
      ACCT_LAST_ERROR="clicking the Full name header did not change its sort state ($before) -- the search could not be applied"
      return 1
    fi
    [ "$after" = "asc" ] && break
  done
  for i in $(seq 1 15); do
    r="$(acct_list_settled "$term")"
    case "$r" in
      ROWS:*) return 0 ;;
      EMPTY)  empties=$((empties+1)); [ "$empties" -ge 2 ] && return 0 ;;
      *)      empties=0 ;;
    esac
    sleep 1
  done
  ACCT_LAST_ERROR="the account list never settled on the search '$term' (last: $r)"
  return 1
}

# acct_row <login> -- the row for that EXACT login, as
# "<full name> | <login> | <roles> | <last login> | <active> | <employment>", or ''.
#
# Exact equality on the Login cell, not a substring of the row: 'e2e_consultant' is a
# prefix of 'e2e_consultant2', and 'manual_consultant' of 'manual_consultant2', so a
# contains-match would happily act on the wrong account -- and the search box itself is
# a contains-match on name OR login.
acct_row() {
  acct_filter "$1" || return 0
  acct_ev "() => { const l=document.querySelector('.mx-name-lstAccountOverview'); if(!l) return ''; for (const r of [...l.querySelectorAll('.mx-name-cntAccountOverviewRow')]) { const g=(n)=>(((r.querySelector('.mx-name-'+n)||{}).innerText)||'').replace(/\\s+/g,' ').trim(); if (g('txtRowLogin')!=='$1') continue; return [g('txtRowFullName'), g('txtRowLogin'), g('cellRoles'), g('txtRowLastLogin'), g('cellActive'), g('txtRowEmploymentStatus')].join(' | '); } return ''; }"
}

# acct_state <login> -- "Blocked=<b> Active=<a>" read through the data API.
#
# Worth its own round trip because a blocked account is INDISTINGUISHABLE from a wrong
# password at the login form, and that is the most confusing failure this whole surface
# produces: the verification step would report "the restored password does not work" for
# an account whose password is perfectly fine and which is simply locked out.
acct_state() {
  acct_ev "() => new Promise(function(res){ try { mx.data.get({ xpath: \"//Administration.Account[Name='$1']\", filter:{amount:1}, callback:function(o){ if(!o.length) return res('ABSENT'); res('Blocked='+o[0].get('Blocked')+' Active='+o[0].get('Active')); }, error:function(e){ res('ERR:'+((e&&e.message)||'retrieve-refused')); } }); } catch(e) { res('ERR:'+e.message); } })"
}

# acct_validation -- whatever the widgets are currently complaining about.
acct_validation() {
  acct_ev "() => [...document.querySelectorAll('.mx-validation-message')].filter(e=>e.offsetParent!==null).map(function(e){ return (e.innerText||'').trim(); }).filter(Boolean).join(' ~ ')"
}

# acct_click_caption <regex> -- click the LAST visible button whose text matches.
#
# Last, not first: these forms stack popups (the password dialog opens over the edit
# form) and both layers have a Cancel. The innermost is the one on screen, and it is last
# in DOM order.
acct_click_caption() {
  acct_ev "() => { const bs=[...document.querySelectorAll('button, a[role=button]')].filter(e=>e.offsetParent!==null); const m=bs.filter(e=>new RegExp('^($1)\$','i').test((e.innerText||'').trim())); if(!m.length) return 'NOBUTTON:'+bs.map(function(e){ return (e.innerText||'').trim(); }).filter(Boolean).join(','); m[m.length-1].click(); return 'ok'; }"
}

# acct_form_field <label-regex> -- the .mx-name-* wrapper of the visible input whose
# form-group label matches, or NONE.
#
# Resolved at runtime, by LABEL, because the password dialog that opens over Edit Account
# is still auto-named (its "Confirm password" box is textBox1), and the account forms'
# own fields were auto-named too until TT-815. Takes the LAST match, for the stale-copy
# reason above acct_overview_open.
acct_form_field() {
  acct_ev "() => { const ins=[...document.querySelectorAll('input')].filter(i=>i.offsetParent!==null); let found=''; for (const i of ins) { const grp=i.closest('.form-group'); const lbl=grp?((grp.querySelector('label')||{}).innerText||'').trim():''; if(!/$1/i.test(lbl)) continue; let w=i; for(let k=0;k<6&&w;k++){ const m=(w.className||'').toString().match(/mx-name-[A-Za-z0-9_]+/); if(m){ found=m[0]; break; } w=w.parentElement; } } return found || 'NONE'; }"
}

# acct_fill_field <wrapper-class> <value> -- fill the LIVE copy of a form field.
#
# playwright-cli fill is strict: a selector matching several elements is refused
# outright and aborts the run. acct_overview_open should make duplicates impossible; this
# makes them harmless as well, by addressing the LAST match in DOM order, which is the
# most recently opened and therefore the live one.
acct_fill_field() {
  local wrap="$1" val="$2" n
  if ! n="$(acct_ev_num "() => String(document.querySelectorAll('.$wrap input').length)")"; then
    ACCT_LAST_ERROR="could not count '.$wrap input' after 4 tries (got [$n]) -- the browser stopped answering"
    return 1
  fi
  case "$n" in
    0) ACCT_LAST_ERROR="'.$wrap input' is not on the form at all"; return 1 ;;
    1) tt_fill ".$wrap input" "$val"; return 0 ;;
    *) acct_log "note: $n copies of .$wrap on screen -- filling the last"
       tt_fill ":nth-match(.$wrap input, $n)" "$val"; return 0 ;;
  esac
}

# acct_open_edit <login> -- open Administration.Account_Edit for that row, from a fresh page.
acct_open_edit() {
  local user="$1" i r
  acct_overview_open || return 1
  acct_filter "$user" || return 1
  r="$(acct_ev "() => { const l=document.querySelector('.mx-name-lstAccountOverview'); if(!l) return 'NOLIST'; for (const r of [...l.querySelectorAll('.mx-name-cntAccountOverviewRow')]) { if ((((r.querySelector('.mx-name-txtRowLogin')||{}).innerText)||'').trim()!=='$user') continue; const a=r.querySelector('a[aria-label=\"Edit Account\"]'); if(!a) return 'NOEDIT'; a.click(); return 'ok'; } return 'NOROW'; }")"
  case "$r" in
    ok) : ;;
    NOROW)  ACCT_LAST_ERROR="no account with the login '$user' is in the list"; return 1 ;;
    NOLIST) ACCT_LAST_ERROR="Account Overview rendered no list at all"; return 1 ;;
    *)      ACCT_LAST_ERROR="could not open Edit Account for '$user' ($r)"; return 1 ;;
  esac
  for i in $(seq 1 12); do
    [ "$(acct_ev "() => String(!!document.querySelector('.mx-name-btnSave'))")" = "true" ] && return 0
    sleep 1
  done
  ACCT_LAST_ERROR="the Edit Account form for '$user' never rendered"
  return 1
}

# acct_unblock <login> -- clear a failed-login lockout, if one is set.
#
# A SEPARATE save, deliberately. The password dialog's confirm action closes both layers
# and commits, so a Blocked change made just before it appears to persist -- but relying
# on one microflow to commit another form's edit is exactly the coupling that breaks
# silently later. Save the unblock, then reopen for the password.
acct_unblock() {
  local user="$1" state
  state="$(acct_state "$user")"
  case "$state" in
    ABSENT) ACCT_LAST_ERROR="$user: no such account"; return 1 ;;
    ERR:*)  acct_log "note: could not read $user's state ($state); continuing"; return 0 ;;
    *"Blocked=true"*) : ;;
    *) return 0 ;;
  esac

  acct_log "$user is BLOCKED (failed-login lockout) -- clearing the flag first"
  acct_open_edit "$user" || return 1
  acct_ev "() => { const g=[...document.querySelectorAll('.form-group')].filter(e=>e.offsetParent!==null); for (const x of g) { const l=((x.querySelector('label')||{}).innerText||'').trim().toLowerCase(); const c=x.querySelector('input[type=checkbox]'); if (c && l==='blocked') { if (c.checked) c.click(); return String(c.checked); } } return 'NOBOX'; }" >/dev/null
  sleep 1
  acct_click_caption "save" >/dev/null
  sleep 5
  tt_clear_dialogs 4 >/dev/null 2>&1 || true
  state="$(acct_state "$user")"
  case "$state" in
    *"Blocked=true"*) ACCT_LAST_ERROR="$user: the Blocked flag is still set after saving the Edit Account form"; return 1 ;;
  esac
  acct_log "$user unblocked ($state)"
  return 0
}

# acct_set_password <login> <newpass> -- set that account's password as the administrator.
#
# Exit codes are three-way ON PURPOSE, because the two failure kinds want opposite
# handling from a caller walking a chain of passwords:
#
#   0  the change was accepted
#   1  MECHANICAL failure -- the form did not open, a box was missing, the browser stopped
#      answering. Nothing is known about the account's password; say so and stop.
#   2  REFUSED -- the form rendered, took the value, and the app rejected it (too short,
#      too weak, or the same as the one it already has). The account's password is
#      UNCHANGED and still whatever it was, which is a safe state to continue from.
#
# Collapsing those two into "failed" is what would make this dangerous: a caller cannot
# tell whether it may keep going, and the honest answer differs.
#
# It does NOT verify the password works. It cannot -- only the account itself can prove
# that, by signing in. That is a separate step, and it is the one that actually matters.
acct_set_password() {
  local user="$1" new="$2" i ok="" f_new f_conf bad r
  ACCT_LAST_ERROR=""

  acct_open_edit "$user" || return 1

  r="$(acct_click_caption "change password")"
  case "$r" in
    ok) : ;;
    *)  ACCT_LAST_ERROR="$user: no 'Change password' button on the Edit Account form ($r)"
        acct_click_caption "cancel" >/dev/null; return 1 ;;
  esac

  for i in $(seq 1 12); do
    [ "$(acct_ev "() => String([...document.querySelectorAll('input[type=password]')].filter(e=>e.offsetParent!==null).length >= 2)")" = "true" ] && { ok=1; break; }
    sleep 1
  done
  [ -n "$ok" ] || { ACCT_LAST_ERROR="$user: the Change password dialog never opened"
                    acct_click_caption "cancel" >/dev/null; return 1; }

  f_new="$(acct_form_field '^new password$')"
  f_conf="$(acct_form_field 'confirm')"
  case "$f_new$f_conf" in
    *NONE*) ACCT_LAST_ERROR="$user: the Change password dialog is missing a box (new=$f_new confirm=$f_conf) -- the form has changed shape"
            acct_click_caption "cancel" >/dev/null; return 1 ;;
  esac

  if ! { acct_fill_field "$f_new" "$new" && acct_fill_field "$f_conf" "$new"; }; then
    ACCT_LAST_ERROR="$user: could not fill the Change password dialog -- $ACCT_LAST_ERROR"
    acct_click_caption "cancel" >/dev/null; return 1
  fi
  sleep 1

  # Complained about before the confirm is even pressed: too short, not confirmed. The
  # account is untouched, so this is a refusal, not a mechanical failure.
  bad="$(acct_validation)"
  if [ -n "$bad" ]; then
    ACCT_LAST_ERROR="$user: the dialog rejected the new password before saving: $bad"
    acct_click_caption "cancel" >/dev/null
    return 2
  fi

  # The confirm button's caption has been seen as both "Change" and "Save" on this
  # dialog, so both are accepted -- and in that order, so the more specific one wins when
  # the Edit Account form's own Save is also on screen behind it.
  r="$(acct_click_caption "change")"
  case "$r" in
    ok) : ;;
    *)  r="$(acct_click_caption "save")" ;;
  esac
  case "$r" in
    ok) : ;;
    *)  ACCT_LAST_ERROR="$user: the Change password dialog has neither a 'Change' nor a 'Save' button ($r)"
        acct_click_caption "cancel" >/dev/null; return 1 ;;
  esac

  sleep 6
  tt_clear_dialogs 4 >/dev/null 2>&1 || true

  bad="$(acct_validation)"
  if [ -n "$bad" ]; then
    ACCT_LAST_ERROR="$user: the password change was refused: $bad"
    return 2
  fi
  return 0
}

# acct_self_change_password <login> <current> <new> [ready] -- sign in AS the account and
# change its own password through the profile menu's Password Reset page. Exit codes as
# acct_set_password: 0 changed, 1 mechanical failure, 2 refused (password unchanged).
#
# WHY THIS EXISTS NEXT TO acct_set_password. The two look interchangeable and are not.
# The app forces a password reset 90 days after the account LAST CHANGED ITS OWN
# PASSWORD: Core.ChangeMyPassword (behind Password Reset, and behind the forced-reset
# page) re-arms the 90-day Core.Password_Reset workflow, and that workflow's timer is
# what sets Core.ForceReset to true. An administrator's Change password
# (Core.ACT_Account_ChangePassword) only writes the password -- it never touches that
# workflow. So password-refresh/ churning passwords as the administrator, which it did
# from 2026-09-10 to 2026-11-30, reset no clock at all: each account was still forced to
# reset 90 days after its last self-change, and the nightly fell over on whichever one
# came due (e2e_consultant2/3, e2e_pm, e2e_hr, e2e_tm on 2026-10-25; e2e_consultant on
# 2026-11-15; e2e_pm2 on 2026-11-24). Measured in the model 2026-11-30.
#
# THE FORCED-RESET PAGE IS HANDLED TOO. If the account is already due, signing in lands on
# Core.Force_PasswordReset, which has the same three boxes (Old, New, Confirm) and calls
# the same Core.ChangeMyPassword -- so this clears the flag and re-arms the clock in one go.
#
# The app's only reuse rule here is "must be different from your current password", so
# <new> must differ from <current>.
#
# SIDE EFFECTS: signs the browser OUT of whatever session it had (the administrator's, in
# password-refresh/), and the app emails the account that its password changed.
acct_self_change_password() {
  local user="$1" cur="$2" new="$3" ready="${4:-}" rc i r bad
  ACCT_LAST_ERROR=""
  [ "$cur" != "$new" ] || { ACCT_LAST_ERROR="$user: the new password is the current one, which the app refuses"; return 2; }

  # The suite's own sign-in, in a SUBSHELL so its tt_fail ends only the subshell: it
  # already copes with a session that cookie-clear did not drop and with both sign-in
  # forms (a hand-rolled copy here timed out on dev 2026-11-30). The browser is a separate
  # playwright-cli process, so the signed-in page outlives the subshell. Its message tells
  # a forced reset (state 2: the forced-reset page is now on screen) from a rejection.
  local out
  out="$( ( TT_AUTH_CACHE=0 tt_login "$user" "${ready:-.mx-name-btnProfileMenu}" "$cur" ) 2>&1 )"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    case "$out" in
      *"demands a password change"*) rc=2 ;;
      *"rejected"*|*"incorrect"*)    rc=1 ;;
      *)                             rc=3 ;;
    esac
  fi
  case "$rc" in
    0)
      # The item is an icon plus a caption, so it is matched on its whole text (the
      # deepest element whose text is exactly the caption), and the menu is re-opened
      # until it shows -- the button can render before it responds.
      r=""
      for i in $(seq 1 6); do
        playwright-cli click ".mx-name-btnProfileMenu" >/dev/null 2>&1
        sleep 2
        r="$(acct_ev "() => { const m=[...document.querySelectorAll('body *')].filter(e=>e.offsetParent!==null && /^password reset\$/i.test((e.innerText||'').trim())); if(!m.length) return 'NOITEM'; const el=m[m.length-1]; (el.closest('a,button,[role=menuitem],li')||el).click(); return 'ok'; }")"
        [ "$r" = "ok" ] && break
        playwright-cli press Escape >/dev/null 2>&1
      done
      [ "$r" = "ok" ] || { ACCT_LAST_ERROR="$user: the profile menu has no 'Password Reset' item ($r)"; return 1; } ;;
    2) acct_log "$user is due a forced reset -- completing it on the forced-reset page" ;;
    1) ACCT_LAST_ERROR="$user: sign-in with the current password was rejected (wrong password, or the account is blocked)"; return 1 ;;
    *) ACCT_LAST_ERROR="$user: could not sign in as the account -- $(printf '%s' "$out" | tail -1 | cut -c1-200)"; return 1 ;;
  esac

  # Tag the three boxes by LABEL -- they are auto-named -- so each fill has one target.
  for i in $(seq 1 15); do
    r="$(acct_ev "() => { const ins=[...document.querySelectorAll('input[type=password],input[type=text]')].filter(i=>i.offsetParent!==null); const tag={}; for (const i of ins) { const g=i.closest('.form-group'); const l=g?((g.querySelector('label')||{}).innerText||'').trim().toLowerCase():''; const k=/^old password/.test(l)?'old':(/^new password/.test(l)?'new':(/^confirm password/.test(l)?'confirm':'')); if(!k) continue; document.querySelectorAll('[data-tt-pw=' + k + ']').forEach(e=>e.removeAttribute('data-tt-pw')); i.setAttribute('data-tt-pw', k); tag[k]=1; } return Object.keys(tag).sort().join(','); }")"
    [ "$r" = "confirm,new,old" ] && break
    sleep 1
  done
  [ "$r" = "confirm,new,old" ] \
    || { ACCT_LAST_ERROR="$user: the password page did not show Old, New and Confirm password boxes (found: ${r:-none})"; return 1; }

  tt_fill_commit "[data-tt-pw=old]" "$cur"
  tt_fill_commit "[data-tt-pw=new]" "$new"
  tt_fill_commit "[data-tt-pw=confirm]" "$new"
  sleep 1
  r="$(acct_click_caption "submit|save|change password|reset password")"
  [ "$r" = "ok" ] || { ACCT_LAST_ERROR="$user: no Submit button on the password page ($r)"; return 1; }

  # THE OUTCOME IS PROVEN BY SIGNING IN, NOT READ OFF THE SCREEN. Reading the page after
  # Submit was tried four ways on dev on 2026-11-30 and none was reliable: the client keeps
  # the closed password page in the DOM, so every "is the form gone?" test stayed false on
  # a session that was visibly back on My Timesheets. A refusal is still read from the
  # form's own validation messages; anything else is settled by which password works.
  for i in $(seq 1 15); do
    sleep 1
    bad="$(acct_validation)"
    [ -n "$bad" ] && { ACCT_LAST_ERROR="$user: the app refused the new password: $bad"; tt_clear_dialogs 4 >/dev/null 2>&1; return 2; }
  done
  tt_clear_dialogs 4 >/dev/null 2>&1 || true

  if ( TT_AUTH_CACHE=0 tt_login "$user" "${ready:-.mx-name-btnProfileMenu}" "$new" ) >/dev/null 2>&1; then
    playwright-cli eval "() => { if (window.mx && mx.logout) mx.logout(); }" >/dev/null 2>&1
    sleep 2
    return 0
  fi
  if ( TT_AUTH_CACHE=0 tt_login "$user" "${ready:-.mx-name-btnProfileMenu}" "$cur" ) >/dev/null 2>&1; then
    ACCT_LAST_ERROR="$user: Submit was pressed but the account still signs in with its old password -- the change did not take"
    return 2
  fi
  ACCT_LAST_ERROR="$user: after Submit the account signs in with neither its old nor its new password -- outcome unknown"
  return 1
}
