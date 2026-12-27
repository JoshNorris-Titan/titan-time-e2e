#!/usr/bin/env bash
# Shared fixtures for TT-683 (group export -> one PDF per consultant/project,
# delivered as a ZIP) and TT-652 (the per-file naming standard).
#
# Source AFTER lib/_login.sh:
#   source "$(dirname "$0")/lib/_login.sh"
#   source "$(dirname "$0")/lib/_tt683.sh"
#
# What is under test:
#   Main.ACT_ExportAll_HRDash calls Main.SUB_BuildMonthHelpers, which buckets the
#   AwaitingExport entries by Main.AssignmentEntry_Assignment and creates ONE
#   Main.PDFMonthHelper per Assignment (an Assignment IS the consultant+project
#   pairing). Main.SUB_BuildTimesheetFileName names each helper
#   {yyyy}-{MMdd of month END}-{Last First}-{Project}.pdf. The green button on
#   Main.ExportAll_Waiting runs Main.ACT_PDF_ExportZip, which generates one PDF
#   per helper and hands back a single .zip via ZipHandling.ZipDocuments.
#
# HOW THESE TESTS VERIFY, AND WHY
#   Neither the helper rows nor the PDF filenames are rendered anywhere in the
#   UI, so a screen-only test would pass without proving either ticket. The
#   obvious alternative -- reading Main.PDFMonthHelper over `mxcli oql` -- only
#   works against a LOCAL F5 run: mxcli talks to the M2EE admin API, and Mendix
#   Cloud does not expose that port. These tests are meant to run on dev
#   alongside the rest of the suite, so they verify the ARTEFACT instead:
#
#     1. patch the browser's download paths to capture the file URL
#     2. click the download button
#     3. fetch() that URL from page JS -- same origin, same session cookie
#     4. assert the ZIP magic number and parse the central directory for the
#        entry names
#
#   That runs identically on localhost, dev and acceptance, and proves the real
#   promise (one correctly-named PDF per consultant/project inside one archive)
#   rather than the intermediate state it is built from.
#
#   ZipHandling.ZipDocuments takes each zip entry's name from the FileDocument's
#   Name attribute, which Main.SUB_PDFGenReturn sets from PDFMonthHelper/FileName
#   via JA_GenerateDocument -- so the entry names ARE the TT-652 filenames.
#
# Env: TT_BASE_URL, TT_ROLE_PASS (see lib/_login.sh). No admin port needed.

# ---------------------------------------------------------------- UI helpers

# tt683_tab_labels — the HR dashboard tab strip, discovered rather than
# hardcoded. The tab strip was not part of the widget-naming pass (see
# lib/_tt647.sh) and the awaiting-export tab's label lives in
# Main.HRDashboardTab/TabLabel as DATA, so it cannot be read out of the model.
#
# NO LONGER DISCOVERED (2026-09-28). The discovery kept only ALL-CAPS captions,
# and model 5124c78e (2026-09-21) retitled the six stage tiles to sentence case, so
# it returned nothing and every walk below it gave up having tried no tab at all.
# The tiles are now named widgets (cardKpi*), clicked through tt_hr_try_click_tab,
# which accepts these captions in any case - so the list is simply the six tabs.
tt683_tab_labels() {
  echo "Pending|Manager approval|Client approval|Weekly to process|Monthly to be invoiced|Sent"
}

# THERE IS NO EXPORT ALL ANY MORE (model b2202878 / 771be886, 2026-09-28).
# Monthly to be invoiced lists MONTH GROUPS, and each month's band carries its own
# Export (.mx-name-btnInvoiceExportMonth, running Main.ACT_HRDashboard_ExportMonth,
# which hands that month - and the tab's consultant/project filters - to the
# unchanged Main.ACT_ExportAll_HRDash). So "which month gets exported" is no longer
# a picker state left over from whatever ran before: it is which band's button is
# pressed, and every band's button has the same name. Everything below presses one
# by the month's label, through tt_hr_export_month, and never by "the first Export
# on the page" - the old /^export/i caption fallback would now press whichever month
# happens to sort first.
tt683_has_export_button() {
  [ "$(playwright-cli eval "() => String(!!document.querySelector('$TT_HR_BTN_EXPORT_MONTH'))" 2>/dev/null | _tt_eval_str)" = "true" ]
}

# tt683_open_export_tab — log in as HR and open Monthly to be invoiced, the tab
# that owns the per-month Export. Prints the tab label. Fatal when the tab's month
# list never renders.
#
# Opened by widget rather than found by walking the tabs for an Export button: the
# walk existed because the tab strip was unnamed, and the tiles are named now. A
# month list with no months is still the right tab - the census below says so
# rather than this helper wandering off to look elsewhere.
tt683_open_export_tab() {
  tt_login "e2e_hr" "$TT_HR_READY"
  tt_hr_click_tab "$TT683_TAB_INVOICE" "HR Monthly to be invoiced tab"
  tt_wait_for "$TT_HR_LST_MONTHS" "the Monthly to be invoiced month list (lstInvoiceMonths)"
  echo "$TT683_TAB_INVOICE"
}

# _tt683_month_labels — the month groups on the Monthly tab, pipe joined ("Sep 2026").
_tt683_month_labels() {
  tt_hr_week_labels
}

# tt683_listed_months — every month on the Monthly tab right now, pipe joined, on
# stdout. Fatal if the tab cannot be opened.
#
# verify-tt683-a0 calls this BEFORE it processes anything, when every listed month is
# somebody else's (00-setup has cleared the e2e consultants), and seeds into a month
# that is not listed. Until 2026-12-27 it took the first editable week, about two
# weeks out. Dev's manual review accounts then grew to 580 rows awaiting export in
# every month up to April 2027, no month could be e2e-only, and a1 rightly refused
# to export on every nightly that reached it. Labels only, no per-month census: a
# listed month that turned out to be ours merely costs a few more weeks of walking.
tt683_listed_months() {
  tt683_open_export_tab >/dev/null || return 1
  sleep 3   # the month list's items land a beat after the list itself
  _tt683_month_labels
}

# _tt683_month_select <label> — expand that month (and only it): "ok" or "nf".
_tt683_month_select() {
  case "$(tt_hr_group_expand "$1")" in OK:*) echo ok ;; *) echo nf ;; esac
}

# _tt683_month_census — "<all rows>|<e2e-owned rows>" for the EXPANDED month, with
# its row list paged in. A row's consultant is its txtInvoiceConsultant cell.
_tt683_month_census() {
  tt_hr_group_census "$(_tt683_owned_js)"
}

# tt683_choose_export_month — on the Monthly tab, pick the month to export, or
# REFUSE. Prints the chosen month on stdout and a per-month census on stderr, and
# leaves that month the only one expanded.
#
# A MONTH'S EXPORT EXPORTS THE WHOLE MONTH, NOT JUST OUR ENTRIES.
# Main.ACT_ExportAll_HRDash takes every AwaitingExport entry in the month it is
# handed and Main.SUB_ExportAll flips them all to Exported. Two things went wrong
# when the old Export All pressed whatever month the picker had selected, both seen
# on 2026-09-14:
#   * Rishika's Manual review environment keeps six AwaitingExport weeks on this
#     tab (Jun 2026, all 'Manual Consultant'). Had that month been the selected
#     one, a1 would have exported them, and nothing would have said so.
#   * the selected month held ONE pairing, so a1's split check failed "only one
#     consultant/project pairing was in the archive" (run 34885953025) although
#     a0 had put >= 2 into AwaitingExport - just not in that month.
# So: take the month with the MOST e2e rows among months holding ONLY e2e rows. A
# month holding anyone else's row is never exported, and if there is no e2e-only
# month this fails rather than consume someone else's data.
tt683_choose_export_month() {
  local months m c total own best="" bestn=0 census="" IFS
  months="$(_tt683_month_labels)"
  if [ -z "$months" ] || [ "$months" = "null" ]; then
    tt_fail "refusing to export: the Monthly to be invoiced tab lists no month at all, so nothing is awaiting export. verify-tt683-a0 is what should put e2e entries there."
  fi
  IFS='|'
  for m in $months; do
    unset IFS
    [ -n "$m" ] || { IFS='|'; continue; }
    [ "$(_tt683_month_select "$m")" = "ok" ] || { census="$census $m=unexpandable;"; IFS='|'; continue; }
    c="$(_tt683_month_census)"; total="${c%%|*}"; own="${c##*|}"
    total="${total:-0}"; own="${own:-0}"
    census="$census $m=${own}e2e/${total};"
    if [ "$total" -gt 0 ] && [ "$own" = "$total" ] && [ "$own" -gt "$bestn" ]; then
      best="$m"; bestn="$own"
    fi
    IFS='|'
  done
  unset IFS
  echo "  export census (e2e/all rows):$census" >&2
  [ -n "$best" ] \
    || tt_fail "refusing to export: no month on the Monthly tab holds only e2e rows (${census# }). A month's Export exports EVERY AwaitingExport entry in it, so any of these would consume somebody else's data. verify-tt683-a0 is what should put e2e entries into a month of their own."
  [ "$(_tt683_month_select "$best")" = "ok" ] || tt_fail "could not re-expand month '$best' to export it"
  # Re-check the month actually on screen: the census is only as good as the
  # expansion it was taken under, and this is the last look before a destructive click.
  c="$(_tt683_month_census)"; total="${c%%|*}"; own="${c##*|}"
  [ "${total:-0}" -gt 0 ] && [ "$own" = "$total" ] \
    || tt_fail "refusing to export: month '$best' now shows $own e2e of $total row(s), not the all-e2e month the census found"
  echo "$best"
}

# tt683_click_export_all — choose a safe month, press THAT month's Export, wait for
# Main.ExportAll_Waiting. The name is kept from the Export All days because every
# month export in the suite goes through here, which is why the month choice lives
# here rather than in the specs: verify-hr-reject-after-export presses it best-effort
# with its errors discarded, and must not be able to skip it.
#
# Exports TT683_EXPORTED_MONTH (the month label) for callers that assert on it.
tt683_click_export_all() {
  local month r
  month="$(tt683_choose_export_month)" || exit 1
  export TT683_EXPORTED_MONTH="$month"
  echo "  exporting month: $month" >&2
  r="$(tt_hr_export_month "$month")"
  [ "$r" = "ok" ] \
    || tt_fail "could not press month '$month''s Export (.mx-name-btnInvoiceExportMonth on that month's band): $r"
  local i
  for i in $(seq 1 30); do
    tt683_popup_open && return 0
    sleep 1
  done
  tt_fail "the export popup (Main.ExportAll_Waiting) never appeared after pressing month '$month''s Export"
}

# THE POPUP IS TITLED "Exporting PDF", NOT "Exporting Timesheets".
# This matched the literal string "Exporting Timesheets" anywhere in the body, so
# it never fired and a1/a2 failed with "the 'Exporting Timesheets' popup
# (Main.ExportAll_Waiting) never appeared" - against a popup that appears within
# three seconds and reads:
#     x  Exporting PDF   Your export is ready.   Download Timesheets (ZIP)
# Keyed on the dialog container plus the download button instead, so a further
# wording change cannot silently break it again.
tt683_popup_open() {
  playwright-cli eval "() => { const vis=[...document.querySelectorAll('$TT_DIALOG_SEL')].filter(d=>d.offsetParent!==null); const hasDlg=vis.some(d=>/exporting/i.test(d.innerText||'')); const hasZip=[...document.querySelectorAll('button')].some(e=>e.offsetParent!==null && /download.*zip|zip\)/i.test((e.innerText||'').trim())); return String(hasDlg || hasZip); }" 2>/dev/null | grep -qiw true
}

# tt683_zip_button_caption — caption of the visible download button in the popup.
# Main.ExportAll_Waiting holds two buttons: actionButton1 is the disabled
# placeholder shown while Date is the 1-1-1970 sentinel, actionButton2 is the
# real one. Only one shows at a time.
tt683_zip_button_caption() {
  local i out
  for i in $(seq 1 30); do
    out=$(playwright-cli eval "() => { const b=[...document.querySelectorAll('button')].filter(e=>e.offsetParent!==null).map(e=>(e.innerText||'').trim()).filter(t=>/zip|timesheet/i.test(t)); return b.join('~~'); }" 2>/dev/null | sed -n '2p' | sed -e 's/^\"//' -e 's/\"$//')
    [ -n "$out" ] && { echo "$out"; return 0; }
    sleep 1
  done
  echo ""
}

# ------------------------------------------------- AwaitingExport preconditions
#
# The export tests need entries in AwaitingExport, and NOTHING else in the suite
# puts them there: the TT-647 scenarios stop at ToProcess and the TT-654 ones
# stop at Awaiting*Approval. The ToProcess -> AwaitingExport hop is HR pressing
# "View & Process" on a To Process card and then "Process" on the page that
# opens (Main.HRDashboard btnProcessEntry -> Main.NACT_ProcessEntry ->
# Main.AssignmentEntry_Process -> Main.ACT_AssignmentEntry_Process).
#
# verify-tt683-a0 drives these. They are here rather than in the test so a1/a2
# can top up their own preconditions if they are ever run standalone.

TT683_TAB_TOPROCESS="Weekly to process"
TT683_TAB_INVOICE="Monthly to be invoiced"


# ---------------------------------------------------------------------------
# Reading the exported archive
#
# WHY THIS IS DONE THROUGH THE NETWORK LOG AND NOT THE DOM.
# Main.ACT_PDF_ExportZip ends in a Download file action with
# showFileInBrowser=false. Mendix 11.12.2 performs that by pointing a hidden
# iframe at /file?guid=..., and because the response is an attachment the browser
# turns the navigation into a DOWNLOAD: the iframe's location never changes, its
# src attribute is never set, and it is discarded immediately afterwards. An
# instrumented run proved it - every hook fired with an empty string:
#     rec() saw: {"patched":true,"hits":3,"last":["","",""]}
# One earlier run did capture the URL by reading contentWindow.location on a
# one-second poll, but that was winning a sub-second race, and refetching the URL
# afterwards returned HTTP 560 because the guid stops resolving once the flow
# closes the form.
#
# The browser makes the request regardless and saves the response, so the bytes
# are read off disk with tools/zipreport.py: no second request, and no
# hand-rolled ZIP parsing in the page. HOW the saved file is found is the part
# that went wrong - see _tt683_saved_since.
# ---------------------------------------------------------------------------

# Where the downloaded archive path is parked. Callers invoke these helpers in a
# command substitution, so a shell variable would not survive; a file does.
TT683_ZIP_STATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.tt683-zip.path"
TT683_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TT683_ZIPREPORT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/tools/zipreport.py"

# _tt683_zip_request_index — index of the /file request in the network log, or "".
_tt683_zip_request_index() {
  playwright-cli requests --static 2>/dev/null \
    | grep -oE '^[0-9]+\. \[[A-Z]+\] [^ ]*/file\?[^ ]*' \
    | tail -1 | cut -d. -f1
}

# _tt683_saved_since <marker> — the file playwright saved after <marker> was
# touched, or "" (rc 1).
#
# THE FILE IS FOUND ON DISK, NOT FROM PLAYWRIGHT'S "Downloaded file" LINE.
# The export response carries content-disposition: attachment, so the browser
# saves it into .playwright-cli/ every time. This used to locate it by grepping
#     - Downloaded file 2026-0831-Timesheets.zip to ".playwright-cli\...zip"
# out of `playwright-cli requests`. But that line is not a log entry. It is a
# ONE-SHOT event, attached to the response of whichever playwright-cli command
# happens to be running when the download finishes, and never repeated. When the
# download finished while the Download click's own `eval` was still settling, the
# event rode out on that eval's output - which is discarded - and every later
# `requests` came back without it, however long we polled. Proven on a synthetic
# page with the same hidden-iframe download (2026-09-14):
#     finishes during the click:  click output has it, later requests never do
#     finishes after the click:   the FIRST later command has it, a second does not
#     either way:                 the file is on disk
# Which way it goes depends on how fast the server answers. That is why
# verify-tt706-sent-print never passed, and why verify-tt683-a1/a2 passed for
# weeks and then went red together on 34861080445 with "the browser requested
# /file? (#79) but no download was saved" - while, in the local repro of the same
# run, .playwright-cli/2026-0918-Timesheets.zip sat on disk, written inside the
# step that said no file was saved.
#
# So: touch a marker before the click, and take the newest non-snapshot file in
# the download directory written after it, once its size stops changing.
# Everything else that was tried cannot work, and this is why:
#   * `response-body <n>` returns rc=0 and ONE byte - a download's body is
#     consumed by the download machinery and never retained;
#   * refetching the URL returns 560 with content-type text/html - the guid is
#     genuinely one-shot, so the second request gets a Mendix error page;
#   * nothing is observable from the page at all: the iframe never gets a src and
#     never navigates, because the attachment response is converted to a download.
_tt683_saved_since() {
  local marker="$1" dir f newest="" s1 s2
  for dir in "$PWD/.playwright-cli" "$TT683_ROOT/.playwright-cli"; do
    [ -d "$dir" ] || continue
    for f in "$dir"/*; do
      [ -f "$f" ] && [ "$f" -nt "$marker" ] || continue
      case "${f##*/}" in page-*|console-*|*.crdownload|*.tmp|*.part) continue ;; esac
      if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then newest="$f"; fi
    done
  done
  [ -n "$newest" ] || return 1
  # Written in one piece as far as anyone has seen, but a half-copied archive
  # would fail as a corrupt ZIP and read as a product bug - so wait for it to settle.
  s1="$(wc -c < "$newest" | tr -d ' ')"; sleep 1; s2="$(wc -c < "$newest" | tr -d ' ')"
  [ "$s1" = "$s2" ] && [ "$s2" -gt 0 ] || return 1
  printf '%s\n' "$newest"
}

# _tt683_downloaded_path — the file the last tt683_download_zip_entries captured,
# or "" (rc 1). It is parked BEFORE the ZIP is parsed, so a caller whose download
# turns out to be a single PDF (verify-tt706-sent-print) still gets its path.
_tt683_downloaded_path() {
  [ -f "$TT683_ZIP_STATE" ] || return 1
  local p; p="$(cat "$TT683_ZIP_STATE")"
  [ -n "$p" ] && [ -f "$p" ] || return 1
  printf '%s\n' "$p"
}

# _tt683_download_evidence [request-index] — what became of a download that was
# never announced. Three questions, each of which has a different fix:
#   * what the /file response said it was (content-disposition decides whether
#     the browser saves it or renders it);
#   * what the Mendix client's hidden download iframe ([data-file-downloader])
#     is holding now - an error page rendered there means the response was
#     displayed, not saved;
#   * what IS in .playwright-cli/, newest first, so a save to somewhere
#     unexpected shows up rather than reading as no save at all.
_tt683_download_evidence() {
  local idx="$1"
  if [ -n "$idx" ]; then
    echo "  /file response headers (#$idx):"
    playwright-cli response-headers "$idx" 2>&1 | grep -i -E 'content-(disposition|type|length)|^ *(status|HTTP)' | sed 's/^/    /' | head -8
  fi
  echo "  download iframe: $(playwright-cli eval "() => { const f=document.querySelector('[data-file-downloader]'); if(!f) return 'absent'; let d; try { d=f.contentDocument; } catch(e) { return 'unreadable: ' + e.message; } if(!d) return 'no document'; return (d.location ? d.location.href.replace(/guid=[0-9]+/,'guid=...') : '?') + ' | ' + d.contentType + ' | ' + ((d.body && d.body.innerText) || '').replace(/\s+/g,' ').trim().slice(0,200); }" 2>/dev/null | _tt_eval_str)"
  echo "  .playwright-cli/ newest: $(ls -t .playwright-cli 2>/dev/null | grep -v -E '^(console|page)-' | head -3 | tr '\n' ' ')"
}

# tt683_download_zip_entries — click Download, take the archive playwright saved,
# print one entry name per line. Leaves the path in TT683_ZIP_STATE.
tt683_download_zip_entries() {
  local i path idx marker="$TT683_ZIP_STATE.mark"
  rm -f "$TT683_ZIP_STATE"
  # The marker is the "before" line for _tt683_saved_since. The second's pause
  # keeps a filesystem with coarse timestamps from dating the download level with it.
  touch "$marker"; sleep 1

  playwright-cli eval "() => { const b=[...document.querySelectorAll('button')].filter(e=>e.offsetParent!==null).find(e=>/zip/i.test(e.innerText||'')); if(b){b.click(); return 'ok';} return 'nf'; }" 2>/dev/null | sed -n '2p' | grep -qiw ok \
    || tt_fail "could not click the ZIP download button"

  for i in $(seq 1 30); do
    path="$(_tt683_saved_since "$marker")" && break
    path=""
    sleep 1
  done

  if [ -z "$path" ]; then
    idx="$(_tt683_zip_request_index)"
    if [ -n "$idx" ]; then
      TT683_ZIP_ERR="the browser requested /file? (#$idx) but no new file appeared in .playwright-cli/ within 30s - the response headers below say whether it was still content-disposition: attachment"
    else
      TT683_ZIP_ERR="the browser never requested /file? after the download was clicked"
    fi
    echo "  zip read failed: $TT683_ZIP_ERR" >&2
    echo "  network log tail: $(playwright-cli requests --static 2>/dev/null | tail -6 | tr '\n' ' ')" >&2
    _tt683_download_evidence "$idx" >&2
    return 1
  fi

  printf '%s\n' "$path" > "$TT683_ZIP_STATE"
  echo "  archive: $path ($(wc -c < "$path" | tr -d ' ') bytes)" >&2

  python "$TT683_ZIPREPORT" "$path" names 2>"$TT683_ZIP_STATE.err" || {
    TT683_ZIP_ERR="$(head -1 "$TT683_ZIP_STATE.err" 2>/dev/null)"
    echo "  zip read failed: $TT683_ZIP_ERR" >&2
    return 1
  }
}

# _tt683_zip_path — the archive captured by tt683_download_zip_entries.
_tt683_zip_path() {
  [ -f "$TT683_ZIP_STATE" ] || return 1
  local p; p="$(cat "$TT683_ZIP_STATE")"
  [ -n "$p" ] && [ -f "$p" ] || return 1
  printf '%s\n' "$p"
}

# tt683_zip_records — "<name>~~<crc32>~~<bytes>" per entry. Distinct names are not
# distinct documents; the CRC is what settles content identity.
tt683_zip_records() {
  local p; p="$(_tt683_zip_path)" || return 1
  python "$TT683_ZIPREPORT" "$p" records 2>/dev/null
}

# tt683_zip_pdf_report — "<name>~~OK <bytes>" or "<name>~~BAD <reason>", opening
# each entry. Correct names and distinct CRCs would still pass on an archive full
# of error pages, so this checks the bytes really are PDFs.
tt683_zip_pdf_report() {
  local p; p="$(_tt683_zip_path)" || { echo "ERR no archive was captured"; return 1; }
  python "$TT683_ZIPREPORT" "$p" pdf 2>/dev/null
}

# tt683_toprocess_weeks — the weeks offered on the currently-open tab: its week
# groups on To Process / Sent, its picker on Manager / Client. Pipe joined.
tt683_toprocess_weeks() {
  tt_hr_week_labels
}

# tt683_open_toprocess_tab — select the To Process tab WITHOUT dying if it is
# not reachable. After Main.ACT_AssignmentEntry_Process closes its page the
# dashboard may already have that tab active, and an "already there" state must
# not abort the walk (tt_hr_try_click_tab returns at once when the pane is open).
tt683_open_toprocess_tab() {
  tt_hr_try_click_tab "$TT683_TAB_TOPROCESS" || return 1
  sleep 1
}

# tt683_select_week <label> — make that week the one expanded To Process group.
tt683_select_week() {
  tt_hr_select_week "$1"
}

# E2E-ONLY SCOPE. Processing is one-way and verify-tt683-a1 then flips whatever
# it exported to Exported, so this must never touch a consultant the suite does
# not own. Same reasoning as lib/_testdata.sh: on a shared dev environment,
# draining the whole To Process tab would consume other people's timesheets.
# Cards are matched on the consultant name being one of TT683_E2E_CONSULTANTS.
# Kept identical to the default in lib/_testdata.sh: both answer the same
# question ("which consultants does the suite own"), and if they disagree the
# clear owns a consultant this does not, so seeded rows for that consultant get
# deleted without ever having been processed here.
TT683_E2E_CONSULTANTS="${TT_E2E_CONSULTANTS:-E2E Consultant|E2E Consultant Two|E2E Consultant Three}"

# _tt683_owned_js — JS boolean expression testing whether card text `t` belongs
# to an e2e consultant. Built from TT683_E2E_CONSULTANTS so the list stays in
# one place.
_tt683_owned_js() {
  local n out="" IFS='|'
  for n in $TT683_E2E_CONSULTANTS; do
    [ -n "$n" ] || continue
    out="$out || t.split('\n')[0].trim()==='$n'"
  done
  unset IFS
  echo "(false${out})"
}

# tt683_close_process_popup — dismiss the Process Consultant Timesheet popup.
# Needed when a card turns out not to be processable: leaving its popup open
# blocks every subsequent card on the tab.
tt683_close_process_popup() {
  playwright-cli eval "() => { const v=[...document.querySelectorAll('$TT_DIALOG_SEL')].filter(d=>d.offsetParent!==null); const d=v[v.length-1]; if(!d) return 'none'; const btns=[...d.querySelectorAll('button')].filter(x=>x.offsetParent!==null); const b=btns.find(x=>/^(close|cancel)\$/i.test((x.innerText||'').trim())) || [...d.querySelectorAll('.modal-header button, button.close')].filter(x=>x.offsetParent!==null)[0]; if(b){ b.click(); return 'closed'; } return 'nobutton'; }" >/dev/null 2>&1
  sleep 2
}

# tt683_process_one [skip]
# Process the (skip+1)-th eligible owned card on the week currently selected.
# Prints "<consultant>|<project>".
#
# RETURN CODES MATTER HERE:
#   0  processed, label printed
#   1  no eligible owned card at this offset - the tab is exhausted
#   2  the card opened but its Process page offers NO Process button, so this
#      particular entry cannot be processed. The caller should move to the NEXT
#      card. This used to be conflated with 1, and since the drain does
#      `|| break`, ONE unprocessable card abandoned the whole tab - which is how
#      verify-tt683-a0 came to report "nothing reached AwaitingExport" while
#      sitting on a tab full of perfectly good cards. E2E Dual Approval is the
#      usual culprit: it needs BOTH approvals, so a half-approved entry reaches
#      To Process with no Process action on it.
#
# ROW SELECTION. Since 2026-09-28 To Process is a table: each entry is one
# .mx-name-cntProcessRow holding its own consultant and project cells and its own
# Process button, so a row is read by its named cells and never by walking up from
# a button and guessing where the card ends. Only rows in the EXPANDED group exist,
# and tt683_select_week leaves exactly one expanded.
tt683_process_one() {
  local skip="${1:-0}" label i owned
  owned="$(_tt683_owned_js)"

  label="$(playwright-cli eval "() => { const rows=[...document.querySelectorAll('$TT_HR_LST_ENTRIES')].flatMap(l=>[...l.querySelectorAll('.mx-name-cntProcessRow')]).filter(r=>r.querySelector('$TT_HR_BTN_PROCESS')); let seen=0; for(const r of rows){ const t=((r.querySelector('.mx-name-txtProcessConsultant')||{}).innerText||'').trim(); if(!($owned)) continue; if(!(parseFloat(((r.querySelector('.mx-name-txtProcessTotalHours')||{}).innerText||'0').replace(/[^0-9.]/g,''))>0)) continue; if(seen++ < $skip) continue; return t+'|'+(((r.querySelector('.mx-name-txtProcessProject')||{}).innerText||'?').trim()); } return ''; }" 2>/dev/null | _tt_eval_str)"
  [ -n "$label" ] && [ "$label" != "null" ] || return 1

  [ "$(playwright-cli eval "() => { const rows=[...document.querySelectorAll('$TT_HR_LST_ENTRIES')].flatMap(l=>[...l.querySelectorAll('.mx-name-cntProcessRow')]).filter(r=>r.querySelector('$TT_HR_BTN_PROCESS')); let seen=0; for(const r of rows){ const t=((r.querySelector('.mx-name-txtProcessConsultant')||{}).innerText||'').trim(); if(!($owned)) continue; if(!(parseFloat(((r.querySelector('.mx-name-txtProcessTotalHours')||{}).innerText||'0').replace(/[^0-9.]/g,''))>0)) continue; if(seen++ < $skip) continue; r.querySelector('$TT_HR_BTN_PROCESS').click(); return 'ok'; } return 'nf'; }" 2>/dev/null | _tt_eval_str)" = "ok" ] || return 1
  sleep 4

  # Main.AssignmentEntry_Process opens with a footer 'Process' button. It was
  # auto-named (actionButton3) and matched on its caption until the customer-link
  # security change named it btnProcessConfirm; it is selected by that name now.
  # Visible only: the page is a popup and Mendix leaves closed copies in the DOM.
  # 20 x 2s because the page can be slow to paint on cloud dev.
  local clicked=""
  for i in $(seq 1 20); do
    if [ "$(playwright-cli eval "() => { const b=[...document.querySelectorAll('.mx-name-btnProcessConfirm')].find(e=>e.offsetParent!==null); if(b){b.click(); return 'ok';} return 'nf'; }" 2>/dev/null | _tt_eval_str)" = "ok" ]; then
      clicked=1; break
    fi
    sleep 2
  done
  if [ -z "$clicked" ]; then
    echo "  (skipping '$label' - its Process page shows no .mx-name-btnProcessConfirm)" >&2
    tt683_close_process_popup
    return 2
  fi
  sleep 4

  # ACT_AssignmentEntry_Process ends by completing the workflow task; clear any
  # confirmation it leaves behind so the next card is reachable.
  playwright-cli eval "() => { const d=document.querySelector('.mx-dialog,.mx-window,[role=dialog],[class*=modal]'); if(!d) return 'none'; const b=[...d.querySelectorAll('button')].find(x=>/^(ok|close|yes|confirm)\$/i.test((x.innerText||'').trim())); if(b){b.click(); return 'clicked';} return 'stuck'; }" >/dev/null 2>&1
  sleep 2
  echo "$label"
  return 0
}

# How many DISTINCT consultant/project pairings the drain aims for.
#
# Distinct pairings, not a raw count, because that is what the export tests need:
# two prove the split, a third is margin. Each processed entry costs ~20-25s (open
# tab, pick week, open the Process page, submit, return), and at 3 the seeder
# overran its timeout and left a1/a2 with no AwaitingExport data at all. Raise it
# only if a1 starts reporting a single pairing.
TT683_PROCESS_TARGET="${TT683_PROCESS_TARGET:-2}"

# _tt683_week_pairings — the distinct owned "<consultant>|<project>" labels among
# the processable cards of the week on screen, one per line. Reads each card the
# same way tt683_process_one does, so a label here is a label it would print.
# HOURS ONLY (2026-11-24). A card counts, and is processed, only when its Total
# Hours is above zero. Since TT-826 a zero-hour week is exported but not printed,
# so a month drained from zero-hour cards exports with "no timesheet file to
# download" and no Main.ExportAll_Waiting popup - a1 then failed "the export popup
# never appeared" on a month whose weeks all had 0.00 hours.
_tt683_week_pairings() {
  local owned; owned="$(_tt683_owned_js)"
  playwright-cli eval "() => { const out=new Set(); for(const r of [...document.querySelectorAll('$TT_HR_LST_ENTRIES')].flatMap(l=>[...l.querySelectorAll('.mx-name-cntProcessRow')])){ if(!r.querySelector('$TT_HR_BTN_PROCESS')) continue; const t=((r.querySelector('.mx-name-txtProcessConsultant')||{}).innerText||'').trim(); if(!($owned)) continue; if(!(parseFloat(((r.querySelector('.mx-name-txtProcessTotalHours')||{}).innerText||'0').replace(/[^0-9.]/g,''))>0)) continue; out.add(t+'|'+(((r.querySelector('.mx-name-txtProcessProject')||{}).innerText||'?').trim())); } return [...out].join('\n'); }" 2>/dev/null | _tt_eval_str | grep -v '^null$' | grep .
}

# tt683_process_all_toprocess [max] [week]
# As HR: walk the To Process tab and process owned cards, stopping once
# TT683_PROCESS_TARGET distinct consultant/project pairings have been pushed to
# AwaitingExport (or <max> entries processed). Prints one
# "<consultant>|<project>|<week label>" line per entry actually processed.
#
# An unprocessable card is SKIPPED rather than ending the walk - see the return
# codes on tt683_process_one. Without that, a single half-approved entry took the
# whole drain down with it.
#
# THE SECOND ARGUMENT, `week`, COUNTS THE TARGET WITHIN ONE WEEK, and it is what
# verify-tt683-a0 needs. Export All exports ONE month, so a1 can only see the
# split if two pairings share a month - and without `week` the target is counted
# across the whole tab. Run 34899869829 drained one card from a December week and
# one from a November week, reached 2, stopped, and a0 passed; a1 then exported
# December and found "only one consultant/project pairing". Two pairings from the
# SAME week always share an export month: an entry's month is taken from its
# week's end date (MonthlyHelper.MonthEnd = endOfMonth(addDays(Timesheet/EndDate,
# -1)), docs/plans/TT-652-monthly-pdf-naming.md in the model repo), and a week has
# one end date. So in `week` mode a week is only touched when it offers at least
# TT683_PROCESS_TARGET distinct owned pairings, the count restarts on every week,
# and the walk stops at the first week that reaches it. Skipping the thinner weeks
# also keeps single-pairing cards out of AwaitingExport, where they would only
# compete with the real one for tt683_choose_export_month's pick.
#
# The other callers want *something* awaiting export and discard the output, so
# they keep the tab-wide count.
#
# THE THIRD ARGUMENT, a week (any form tt_week_key reads), limits the walk to that
# one week. verify-tt683-a0 passes it after seeding, when it knows exactly which
# week it just submitted: cloud dev's To Process tab holds 20-odd weeks of other
# people's data, each select-and-count costs several seconds, and walking all of
# them a second time is what pushed a0 to 815s of its 840s budget on 2026-10-26.
tt683_process_all_toprocess() {
  local max="${1:-6}" scope="${2:-tab}" only="${3:-}" done_=0 lbl labels one seen="" uniq=0 skip=0 rc=0 skipped=0 have
  tt_login "e2e_hr" "$TT_HR_READY"
  tt_hr_click_tab "$TT683_TAB_TOPROCESS" "HR To Process tab"
  tt_hr_wait_pane "To Process week groups"

  labels="$(tt683_toprocess_weeks)"
  [ -n "$labels" ] || return 0

  # A week can be listed as several groups with one label (see tt_hr_select_week);
  # number the repeats "<label>#<n>" so every group is opened, not the first each time.
  local occ="" n
  local IFS='|'
  for lbl in $labels; do
    [ -n "$lbl" ] || continue
    unset IFS
    n=$(printf '%s' "$occ" | grep -cxF "$lbl"); occ="$occ$lbl"$'\n'
    [ "$n" -gt 0 ] && lbl="$lbl#$((n + 1))"
    if [ -n "$only" ] && [ "$(tt_week_key "$lbl")" != "$(tt_week_key "$only")" ]; then
      IFS='|'; continue
    fi
    # A week invoiced in a month others already have rows in can never be exported by
    # a1, so processing it would only use it up.
    if [ -n "${TT_SUBMIT_AVOID_MONTHS:-}" ]; then
      case "|$TT_SUBMIT_AVOID_MONTHS|" in *"|$(tt_week_invoice_month "$lbl")|"*) IFS='|'; continue ;; esac
    fi
    tt683_select_week "$lbl" || { IFS='|'; continue; }
    if [ "$scope" = "week" ]; then
      have="$(_tt683_week_pairings | grep -c .)"
      if [ "$have" -lt "$TT683_PROCESS_TARGET" ]; then
        echo "  (week '$lbl': $have owned pairing(s), fewer than $TT683_PROCESS_TARGET - left alone)" >&2
        IFS='|'; continue
      fi
      seen=""; uniq=0
    fi
    skip=0
    while [ "$done_" -lt "$max" ] && [ "$uniq" -lt "$TT683_PROCESS_TARGET" ]; do
      one="$(tt683_process_one "$skip")"; rc=$?
      if [ "$rc" -eq 2 ]; then
        # Step over this card and try the next one on the same week.
        skip=$((skip + 1)); skipped=$((skipped + 1))
        [ "$skip" -le 8 ] || break
        tt683_open_toprocess_tab >/dev/null 2>&1 || true
        tt683_select_week "$lbl" || break
        continue
      fi
      [ "$rc" -eq 0 ] || break
      # A processed card leaves the tab, so the offset has to start over.
      skip=0
      done_=$((done_ + 1))
      echo "$one|$lbl"
      case "$seen" in
        *"[$one]"*) : ;;
        *) seen="$seen[$one]"; uniq=$((uniq + 1)) ;;
      esac
      # Processing navigates away and drops the week selection, so re-open the
      # tab and re-pick the week before looking for the next card.
      tt683_open_toprocess_tab >/dev/null 2>&1 || true
      tt683_select_week "$lbl" || break
    done
    { [ "$done_" -ge "$max" ] || [ "$uniq" -ge "$TT683_PROCESS_TARGET" ]; } && break
    IFS='|'
  done
  unset IFS
  [ "$skipped" -gt 0 ] && echo "  ($skipped card(s) skipped as unprocessable)" >&2
  return 0
}

# ------------------------------------------------------------------ asserts

# tt683_is_month_end <yyyy> <mm> <dd> — 0 when the date is the last day of its
# month. TT-652's highest-risk detail: Main.MonthlyHelper/MonthEnd is an
# UNLOCALIZED DateTime, so SUB_BuildTimesheetFileName must format it with
# formatDateTimeUTC. Plain formatDateTime renders in the session timezone and
# drags a June month-end back to 0629 in America/Chicago.
tt683_is_month_end() {
  local y="$1" m="$2" d="$3" nextmonth
  nextmonth=$(date -d "${y}-${m}-${d} +1 day" +%m 2>/dev/null) || return 2
  [ "$nextmonth" != "$m" ]
}
