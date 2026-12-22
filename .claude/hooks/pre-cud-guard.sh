#!/usr/bin/env bash
# PreToolUse guard for SAP MCP calls (mcp__(sap|abap)_*__).
# Hard-enforces 4 rules from .claude/rules/sap-dev-rule.md §2:
#   1. No agent-driven TR create/delete/modify/release (any server).
#   2. DEV-only mutations: CUD on non-*_dev servers (e.g. *_cus, *_tst, *_prd) is blocked;
#      pure reads remain allowed.
#   3. Custom Z/Y objects only — never touch Standard objects (handles vsp target="TYPE NAME",
#      object_url="/sap/bc/adt/.../name", and explicit name fields).
#   4. TR + Package mandatory for object create/insert/update/modify; TR mandatory for
#      vsp edit/delete (excluding metadata-less sub-ops like UNLOCK/ACTIVATE/PUBLISH_SERVICE).
#      Exception: a create into a LOCAL package ($TMP or any other $-package, never
#      transported) needs no TR — the package itself must still be supplied.
#
# DEPENDENCY-FREE ON PURPOSE: pure bash/sed/grep/tr only (compatible with macOS /bin/bash 3.2
# and Windows Git Bash; no jq/python3).
set -uo pipefail

input=$(cat)

# Extract the FIRST JSON string value for a key (left-to-right, pure bash/grep/sed)
# so nested text inside params.source cannot shadow top-level action/target/tool_name.
json_str() {
  local src="$1" key="$2" raw
  raw=$(printf '%s' "$src" | grep -oE '"'"$key"'"[[:space:]]*:[[:space:]]*"(\\.|[^"\\])*"' | head -n1 \
    | sed -E 's/^"[^"]*"[[:space:]]*:[[:space:]]*"(.*)"$/\1/')
  raw="${raw//\\\\/$'\x01'}"
  raw="${raw//\\\"/\"}"
  raw="${raw//\\\//\/}"
  raw="${raw//$'\x01'/\\}"
  printf '%s' "$raw"
}

tool_name=$(json_str "$input" tool_name)
tool_name_lc=$(printf '%s' "$tool_name" | tr '[:upper:]' '[:lower:]')

# Slice from "tool_input": onward. Falls back to the whole input.
tool_input=$(printf '%s' "$input" | sed -nE 's/.*"tool_input"[[:space:]]*:[[:space:]]*(\{.*)/\1/p')
[[ -z "$tool_input" ]] && tool_input="$input"
payload=$(printf '%s' "$tool_input" | tr '[:upper:]' '[:lower:]')

deny() {
  local reason="${1//\\/ }"
  reason="${reason//\"/\'}"
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$reason"
  exit 0
}

# --- Rule 0: every non-DEV server is STRICTLY READ-ONLY (default-deny allowlist). ---
# Server = middle part of mcp__<server>__<tool>. Only a server whose name ends in "_dev" may
# mutate; everything else (*_cus, *_tst, *_prd, any future one) passes ONLY the read calls
# listed below. Unknown action/op/type => deny. This is the agent-side layer; the vsp-side
# layer is --read-only --transport-read-only in .mcp.json, the SAP-side layer is the user's role.
server=$(printf '%s' "$tool_name_lc" | sed -nE 's/^mcp__([a-z0-9_]+)__.*$/\1/p')
if [[ -n "$server" && "$server" != *_dev ]]; then
  ro_deny() {
    deny "sap-dev-rule.md §2 READ-ONLY server '$server': $1 Not allowed outside *_dev. Stop — run it on the DEV server or ask the user."
  }
  # All values of a key anywhere in the call (lowercased); escaped text inside strings never matches.
  all_vals() {
    printf '%s' "$payload" | grep -oE '"'"$1"'"[[:space:]]*:[[:space:]]*"[^"]*"' \
      | sed -E 's/^.*:[[:space:]]*"([^"]*)"$/\1/'
  }
  # every value of key $1 must be in the space-separated allowlist $2 (no value = ok)
  vals_in() {
    local v rc=0
    set -f  # a value like "*" must not glob-expand
    for v in $(all_vals "$1"); do
      case " $2 " in *" $v "*) ;; *) rc=1; break ;; esac
    done
    set +f
    return $rc
  }
  tool_short="${tool_name_lc##*__}"
  [[ "$tool_short" == "sap" ]] || ro_deny "only the hyperfocused 'SAP' tool is allowed (got '$tool_short'); keep --mode hyperfocused."
  # a duplicated control key could be read differently by this hook and by vsp
  for k in action op target; do
    [[ $(all_vals "$k" | wc -l | tr -d ' ') -le 1 ]] || ro_deny "duplicate '$k' key."
  done
  ro_action=$(all_vals action | head -n1)
  ro_target=$(all_vals target | head -n1)
  case "$ro_action" in
    ""|info|help|read|search|grep|query|lint|revisions)
      exit 0 ;;
    i18n)
      vals_in op "texts data_element_labels message_class_texts texts_get compare_languages" \
        && exit 0
      ro_deny "i18n write op." ;;
    rfc)
      vals_in op "info ping probe describe search read_table" && exit 0
      ro_deny "rfc op other than info/ping/probe/describe/search/read_table (call/run/job execute code)." ;;
    analyze)
      [[ -n "$(all_vals type | head -n1)" ]] || ro_deny "analyze without an explicit params.type."
      vals_in type "abap_help analyze_call_graph analyze_deps application_log call_graph callees callers \
cds_impact check_boundaries class_components cluster_read co_change compare_call_graphs completion \
context cr_boundaries cr_history definition documentation dump_impact effects explain_dump fm_test_data \
get_dump get_pretty_printer_settings get_trace graph_stats group_dumps health img_activity img_search \
impact inactive_objects job_list job_log list_dumps list_sql_traces list_traces loads object_structure \
parse_abap pretty_print references similar_dumps spool_list spool_read sql_trace_state syntax_check \
tr_boundaries type_hierarchy usage_examples variants where_used_config" && exit 0
      ro_deny "analyze type not on the read allowlist (execute_abap/check_abap/trace_execution/set_* run or write)." ;;
    system)
      if [[ -z "$(all_vals type | head -n1)" ]]; then
        case "$ro_target" in info|components|connection|features) exit 0 ;; esac
        ro_deny "system target '$ro_target' not on the read allowlist."
      fi
      vals_in type "system_info components connection features list_transports get_transport \
get_user_transports get_transport_info transport_status transport_buffer import_status \
git_types git_import_status" && exit 0
      ro_deny "system type not on the read allowlist." ;;
    debug)
      case "$ro_target" in get_variants|get_text_elements) exit 0 ;; esac
      ro_deny "debug '$ro_target' (breakpoints, sessions, RUN_REPORT, CALL_RFC, MOVE, SET_* )." ;;
    *)
      ro_deny "action '$ro_action' (edit/create/delete/test/... are DEV-only)." ;;
  esac
fi

# --- Rule 1: agent must never create/delete/modify/release a Transport Request itself. ---
# Covers both generic phrasing (transport_request / trkorr + verb) and real vsp actions
# (create_transport / release_transport / delete_transport), while allowing read-only
# list_transports / get_transport / get_user_transports / get_transport_info.
tr_token='(transport[_ ]?request|trkorr)'
verb='(create|delete|remove|release|change|modify)'
if echo "$payload" | grep -qE "${tr_token}.{0,60}${verb}" \
   || echo "$payload" | grep -qE "${verb}.{0,60}${tr_token}" \
   || echo "$payload" | grep -qE '"(create|delete|remove|release|change|modify)_transport"'; then
  deny "sap-dev-rule.md: agent must never create/delete/modify/release a Transport Request. Stop and ask the user to supply/manage the TR."
fi

# Classify action & target (works for both vsp SAP(action, target, params) and generic MCP tools).
action=$(json_str "$payload" action)
[[ -z "$action" ]] && action=$(json_str "$payload" operation)
[[ -z "$action" ]] && action=$(json_str "$payload" method)
target_raw=$(json_str "$tool_input" target)
target_lc=$(printf '%s' "$target_raw" | tr '[:upper:]' '[:lower:]')
sys_type=$(json_str "$payload" type)

is_cud="no"
is_create_like="no"
is_edit_or_del="no"
case "$action" in
  create|insert|update|modify)
    is_cud="yes"; is_create_like="yes" ;;
  edit|delete|activate)
    is_cud="yes"; is_edit_or_del="yes" ;;
  system)
    case "$sys_type" in
      install_*|deploy_*|rename)
        is_cud="yes"; is_create_like="yes" ;;
    esac ;;
esac
if echo "$payload" | grep -qE '\b(create|insert|update|modify|edit|delete|activate)_object\b'; then
  is_cud="yes"
  if echo "$payload" | grep -qE '\b(create|insert|update|modify)_object\b'; then
    is_create_like="yes"
  else
    is_edit_or_del="yes"
  fi
fi

[[ "$is_cud" == "no" ]] && exit 0

# --- Rule 2: DEV-only mutations (block CUD on non-*_dev SAP servers such as *_cus/*_tst/*_prd). ---
if [[ -n "$tool_name_lc" ]] && echo "$tool_name_lc" | grep -qE '^mcp__(sap|abap)_' \
   && ! echo "$tool_name_lc" | grep -qE '_dev__'; then
  deny "sap-dev-rule.md §2: DEV only — refusing SAP mutation on non-DEV server '$tool_name'. Stop and confirm with the user."
fi

# --- Rule 3: Custom Z/Y objects only — never touch Standard objects. ---
# Resolve target object name from: (a) explicit name fields, (b) vsp target="TYPE NAME",
# (c) ADT object_url/object_uri path segment.
obj_name=$(printf '%s' "$tool_input" | grep -oE '"(object_name|objectname|name|obj_name|target_name|class_name|program_name|service_name|newname|oldname)"[[:space:]]*:[[:space:]]*"[^"]+"' \
  | head -n1 | sed -E 's/.*:[[:space:]]*"([^"]+)"/\1/')

if [[ -z "$obj_name" && -n "$target_raw" ]]; then
  case "$target_lc" in
    object|devc|tabl|clone|clas_test_include|program|class_with_tests|editsource|lock|update_source|unlock|activate|activate_package|publish_service|unpublish_service)
      ;; # sub-operation keyword, not an object name
    *)
      # Format "TYPE NAME" (e.g. "CLAS ZCL_TEST") or bare "ZCL_TEST" -> take last token
      obj_name="${target_raw##* }"
      ;;
  esac
fi

if [[ -z "$obj_name" ]]; then
  obj_url=$(json_str "$tool_input" object_url)
  [[ -z "$obj_url" ]] && obj_url=$(json_str "$tool_input" object_uri)
  if [[ -n "$obj_url" ]]; then
    # Strip query string and trailing ADT resource suffixes (/source/main, /includes/..., /objectstructure)
    clean_url="${obj_url%%\?*}"
    clean_url=$(printf '%s' "$clean_url" | sed -E 's#/(source|includes)/.*$##; s#/objectstructure$##; s#/$##')
    obj_name="${clean_url##*/}"
  fi
fi

if [[ -n "$obj_name" ]]; then
  obj_lc=$(printf '%s' "$obj_name" | tr '[:upper:]' '[:lower:]')
  first_char="${obj_lc:0:1}"
  # Packages (DEVC) may legitimately be $TMP or $Z*/$Y*; all other objects must start with Z/Y.
  is_valid_custom="no"
  if [[ "$first_char" == "z" || "$first_char" == "y" ]]; then
    is_valid_custom="yes"
  elif [[ "$target_lc" == "devc" ]] && [[ "$obj_lc" == '$tmp' || "$obj_lc" == '$z'* || "$obj_lc" == '$y'* ]]; then
    is_valid_custom="yes"
  fi
  if [[ "$is_valid_custom" == "no" ]]; then
    deny "sap-dev-rule.md: Custom Z/Y objects only. Target object '$obj_name' does not match Z*/Y* naming — never touch Standard objects."
  fi
fi

# --- Rule 4: TR + Package discipline ---
# SAP TR format: 3-char SID + 1-char category letter (K/T/...) + 6-digit number, e.g. DEVK900123.
has_tr="no"
echo "$payload" | grep -qE '[a-z0-9]{3}[a-z][0-9]{6}' && has_tr="yes"
echo "$payload" | grep -qE '"transport"[[:space:]]*:[[:space:]]*"local(_object)?"' && has_tr="yes"

has_pkg="no"
echo "$payload" | grep -qE '"(package|package_name|packagename|dev_class|devclass)"' && has_pkg="yes"

# Local package = name starting with '$' ($TMP, $ZDEV...): objects there are never transported.
is_local_pkg="no"
echo "$payload" | grep -qE '"(package|package_name|packagename|dev_class|devclass)"[[:space:]]*:[[:space:]]*"\$[a-z0-9_/]*"' \
  && is_local_pkg="yes"

# vsp edit/create sub-operations that do not take TR+Package in ADT:
# - UNLOCK, ACTIVATE, ACTIVATE_PACKAGE, PUBLISH_SERVICE, UNPUBLISH_SERVICE
# - UPDATE_SOURCE / CLAS_TEST_INCLUDE when carrying an existing lock_handle (TR bound at LOCK)
has_lock="no"
echo "$payload" | grep -qE '"lock_handle"[[:space:]]*:[[:space:]]*"[^"]+"' && has_lock="yes"

if [[ "$action" == "edit" ]]; then
  case "$target_lc" in
    unlock|activate|activate_package|publish_service|unpublish_service)
      exit 0 ;;
    update_source)
      [[ "$has_lock" == "yes" || "$has_tr" == "yes" ]] && exit 0 ;;
  esac
  # High-level edit / EDITSOURCE / LOCK operates on an existing object (no package param in vsp);
  # enforce TR presence (unless lock_handle already supplied for low-level call).
  if [[ "$has_tr" == "no" ]]; then
    deny "sap-dev-rule.md: TR mandatory for object edit. Missing transport request — stop and ask the user to supply it (do not auto-generate a TR)."
  fi
  exit 0
fi

if [[ "$action" == "delete" ]]; then
  # vsp delete operates on an existing object_url (no package param in vsp); enforce TR.
  if [[ "$has_tr" == "no" ]]; then
    deny "sap-dev-rule.md: TR mandatory for object delete. Missing transport request — stop and ask the user to supply it."
  fi
  exit 0
fi

if [[ "$target_lc" == "clas_test_include" && "$has_lock" == "yes" ]]; then
  exit 0
fi

if [[ "$is_create_like" == "yes" || "$action" == "activate" ]]; then
  # create into a local ($-) package: no TR exists for it, the package is enough
  [[ "$is_create_like" == "yes" && "$is_local_pkg" == "yes" ]] && exit 0
  if [[ "$has_tr" == "no" || "$has_pkg" == "no" ]]; then
    deny "sap-dev-rule.md: TR + Package mandatory for object CUD. Missing here — stop and ask the user to supply them (do not auto-generate a TR)."
  fi
fi

exit 0
