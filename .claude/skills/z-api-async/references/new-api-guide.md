# Z_API_ASYNC — Building a New Async API

Step-by-step for plugging a new inbound API into the engine. Derived from the first real API `ZCL_IB_PS_STRUCT_LOAD` (package `ZKHPHSXTC`) and the engine source mirror of 2026-12-03. Code below is a **skeleton** ([Inference] assembled from `ZCL_IB_PS_STRUCT_LOAD`, not compiled as-is — `<...>` are placeholders).

## 0. When to use the engine

- Use it when the synchronous path is too slow for the partner's HTTP timeout (KHPHSXTC: standard OData create was too slow — perf report in project `bmw-ps-api`; EML batch 20/commit measured ~10× faster for milestones and ~2× for demands, plan §9.2).
- The partner must accept: 202 + later result (callback once, no retry) + GET status polling by `requestId`.
- Stay synchronous ([Skill: z-api-fwk]) when the work fits in one HTTP call.

## 1. What already exists (engine side — do NOT recreate)

| Prerequisite | State (dated) | Note |
|---|---|---|
| Dispatcher job (template `ZAPI_ASYNC_DISPATCH_TMPL`, `P_REQ = *`) scheduled periodically by a **business user** in the Application Jobs app | Scheduled on CUS (ledger: MIN1 run 2026-12-01) [Unverified: current schedule/interval in each client] | Without it every request stays `QUEUED` forever. That user needs IAM app `ZAPI_ASYNC_JOB_CAT_SAJC` via business catalog/role (TS 15.5) |
| Config `ZAPI_ASYNC_STATUS` (I, `ZCL_IB_ASYNC_CHECK_STATUS`) | CUS 100 OK (2026-12-01); DEV 080 not present | Generic GET status for every async API |
| Config `ZAPI_ASYNC_NOTI` (O, scenario `ZCS_API_ASYNC`, service `ZOB_ASYNC_NOTI_REST`, POST, `application/json`) | CUS OK; `log_enable` recommended `X` | Shared callback for every async API (D18) |
| `ZMC_API_ASYNC` 001–025, lock `EZ_API_ASYNC`, job catalog/templates | Active DEV + CUS | |

Config rows are **client-dependent data** (DEV 080 / CUS 100 share one repository but not config — project.md). Create them in every client that runs the API, via Fiori `ZAPI_FWK_CONFIG` only.

## 2. Objects to create per API (in the API's business package, D7)

| # | Object | Notes |
|---|---|---|
| 1 | Message class `ZMC_<API>` | API-specific texts + codes (D17). Generic texts stay in `ZMC_API_ASYNC` |
| 2 | Handler/processor class `ZCL_IB_<API>` | `INTERFACES zif_api_inbound_handler, zif_api_async_processor, if_http_service_extension` (D5, D13) |
| 3 | HTTP service `ZIB_<API>` (handler = class #2) + its SCO2 added to an inbound comm. scenario | KHPHSXTC: `ZIB_KHPHSXTC` in `ZCS_KYTA`. Setup → [Skill: btp-abap-environment] |
| 4 | Config row in `ZAPI_FWK_CONFIG` (§5) | Per client |
| 5 | AUnit test class (§6) | |

Names → [Skill: naming-convention]. TR + Package before each create (§2); [Skill: activation-guard] after each.

[Inference] No `S_START` authorization on the inbound IAM app is needed any more: `submit` schedules no job since D19 (TS O1 asked for `S_START` per API before D19 superseded it).

## 3. `handle_request` — synchronous part (order matters)

1. **Headers** (case-insensitive lookup): `x-request-id` missing → 400 `MISSING_HEADER` (msg 001); `strlen > 80` or `= zcl_api_async_engine=>c_dispatch_marker` (`*`) → 400 `INVALID_HEADER` (msg 002). Set `ev_transaction_number` early (log key).
2. **Known key** — `zcl_api_async_engine=>find( )` (wrap in a `TEST-SEAM`): same api_id (compare `to_upper`) → **200** + `get_status_json( iv_request_id )` (no items, no envelope), nothing validated or created; other api_id → **409** `DUPLICATE_REQUEST_ID` (msg 025, target `x-request-id`).
3. **Parse** `zcl_api_async_json=>parse( iv_request_payload )` — raises `INVALID_JSON` (msg 003).
4. **Validate everything synchronously** and collect all errors (`tt_error_detail`) → 400 with `error.code` = first detail code; KHPHSXTC caps details at 100 (`shortcut:`). Include: structure, field mapping dry run (`zcl_api_async_field_mapper=>map` into the same EML row type the job uses), forbidden/read-only fields (`it_forbidden` — a read-only field reaching EML dumps the job, D25), business rules, existence checks against SAP, size limit (API's own constant; KHPHSXTC `c_max_elements = 10000`).
5. **Build items** in the exact processing order, all `PENDING`, `array`/`index` = position in the client payload (0-based index).
6. **Submit** → 202 `{requestId, status, ...}` (KHPHSXTC adds `received` counts per array); `is_duplicate` (race lost) → 200.
7. `CATCH zcx_api_async` → HTTP by `code`: `INVALID_JSON` 400, `DUPLICATE_REQUEST_ID` 409, else 500; body `build_error( iv_code = lx->code iv_message = lx->get_text( ) )`.

LUW: `submit` commits itself — the handler stages nothing else (Z_API_FWK handler LUW contract, [Skill: z-api-fwk]).

```abap
CLASS zcl_ib_<api> DEFINITION PUBLIC FINAL CREATE PUBLIC.
  PUBLIC SECTION.
    INTERFACES zif_api_inbound_handler.
    INTERFACES zif_api_async_processor.
    INTERFACES if_http_service_extension.
    CONSTANTS c_push_api_id   TYPE string  VALUE `ZAPI_ASYNC_NOTI`.   " shared callback (D18); blank = no push
    CONSTANTS c_message_class TYPE symsgid VALUE '<ZMC_API>'.        " API-specific messages (D17)
  PRIVATE SECTION.
    DATA mt_nodes TYPE zcl_api_async_json=>tt_node.
    DATA mt_items TYPE zif_api_async_types=>tt_item.
    "! parse result -> errors + MT_ITEMS (PENDING, processing order); no DB writes
    METHODS read_elements RETURNING VALUE(rt_errors) TYPE zif_api_async_types=>tt_error_detail.
    CLASS-METHODS header
      IMPORTING it_headers TYPE zif_api_fwk_types=>tt_name_value iv_name TYPE string
      RETURNING VALUE(rv_value) TYPE string.
    CLASS-METHODS error_response
      IMPORTING it_errors TYPE zif_api_async_types=>tt_error_detail
      RETURNING VALUE(rv_json) TYPE string.
ENDCLASS.

CLASS zcl_ib_<api> IMPLEMENTATION.
  METHOD if_http_service_extension~handle_request.
    " own HTTP service per API; routing stays with Z_API_FWK (header x-api-id + config row)
    NEW zcl_api_fwk( )->execute_inbound( io_request = request io_response = response ).
  ENDMETHOD.

  METHOD zif_api_inbound_handler~handle_request.
    DATA lt_errors       TYPE zif_api_async_types=>tt_error_detail.
    DATA lv_exists       TYPE abap_bool.
    DATA lv_existing_api TYPE string.
    TRY.
        DATA(lv_request_id) = header( it_headers = it_headers iv_name = `x-request-id` ).
        ev_transaction_number = lv_request_id.
        IF lv_request_id IS INITIAL.
          lt_errors = VALUE #( ( zcl_api_async_field_mapper=>detail(
                                   iv_code = zif_api_async_types=>cs_code-missing_header iv_msgno = '001'
                                   iv_v1 = 'x-request-id' iv_target = `x-request-id` ) ) ).
        ELSEIF strlen( lv_request_id ) > 80 OR lv_request_id = zcl_api_async_engine=>c_dispatch_marker.
          lt_errors = VALUE #( ( zcl_api_async_field_mapper=>detail(
                                   iv_code = zif_api_async_types=>cs_code-invalid_header iv_msgno = '002'
                                   iv_v1 = 'x-request-id' iv_v2 = lv_request_id iv_target = `x-request-id` ) ) ).
        ENDIF.
        IF lt_errors IS NOT INITIAL.
          ev_http_status = 400. ev_response_payload = error_response( lt_errors ). RETURN.
        ENDIF.

        TEST-SEAM existing_request.
          zcl_api_async_engine=>find( EXPORTING iv_request_id = CONV #( lv_request_id )
                                      IMPORTING ev_exists = lv_exists ev_api_id = lv_existing_api ).
        END-TEST-SEAM.
        IF lv_exists = abap_true.
          IF to_upper( lv_existing_api ) <> to_upper( iv_api_id ).
            ev_http_status      = 409.
            ev_response_payload = error_response( VALUE #( ( zcl_api_async_field_mapper=>detail(
                                    iv_code = zif_api_async_types=>cs_code-duplicate_request_id iv_msgno = '025'
                                    iv_v1 = lv_request_id iv_v2 = lv_existing_api iv_target = `x-request-id` ) ) ) ).
            RETURN.
          ENDIF.
          ev_http_status      = 200.
          ev_response_payload = zcl_api_async_engine=>get_status_json( iv_request_id = CONV #( lv_request_id ) ).
          RETURN.
        ENDIF.

        mt_nodes  = zcl_api_async_json=>parse( iv_request_payload ).
        lt_errors = read_elements( ).                         " + checks against SAP
        IF lt_errors IS NOT INITIAL.
          ev_http_status = 400. ev_response_payload = error_response( lt_errors ). RETURN.
        ENDIF.

        DATA(ls_result) = zcl_api_async_engine=>submit( VALUE #(
                            api_id          = iv_api_id
                            request_id      = CONV #( lv_request_id )
                            serial_key      = `<key that must run one at a time>`
                            request_payload = iv_request_payload
                            push_api_id     = c_push_api_id
                            items           = mt_items ) ).
        ev_http_status      = COND #( WHEN ls_result-is_duplicate = abap_true THEN 200 ELSE 202 ).
        ev_response_payload = zcl_api_async_json=>obj( VALUE #(
          ( name = `requestId` json = zcl_api_async_json=>str( lv_request_id ) )
          ( name = `status`    json = zcl_api_async_json=>str( ls_result-status ) ) ) ).
      CATCH zcx_api_async INTO DATA(lx_async).
        ev_http_status      = SWITCH #( lx_async->code
                                        WHEN zif_api_async_types=>cs_code-invalid_json         THEN 400
                                        WHEN zif_api_async_types=>cs_code-duplicate_request_id THEN 409
                                        ELSE 500 ).
        ev_response_payload = zcl_api_async_json=>build_error( iv_code    = lx_async->code
                                                               iv_message = lx_async->get_text( ) ).
    ENDTRY.
  ENDMETHOD.
  " process / get_result_selector: see §4
ENDCLASS.
```

`error_response` in KHPHSXTC: `build_error( iv_code = it_errors[ 1 ]-code iv_message = detail( iv_code = ... iv_msgno = '004' iv_v1 = lines( it_errors ) )-message it_details = <first 100> )`.

## 4. `process` — background part

Engine guarantees before the call: status `RUNNING`, serial-key lock held, request body verified (length + SHA-256), `it_items` = stored items (initially all `PENDING`), batch size resolved.

1. `mt_items = it_items`; re-parse `iv_payload`; rebuild the element list with the **same deterministic order** as at submit (KHPHSXTC reuses `read_elements` and then restores `mt_items = it_items`).
2. Re-run the SAP-dependent checks; data may have changed between submit and run → raise `ZCX_API_ASYNC` with the first error code (request `FAILED`). Element count differs from `lines( it_items )` → raise too (`INTERNAL_ERROR`, "element count changed").
3. Loop in batches of `nmax( val1 = io_context->get_batch_size( ) val2 = 1 )`:
   - `MODIFY ENTITIES OF <bo> [PRIVILEGED] ... FAILED ... REPORTED ...` (KHPHSXTC: active create with `%is_draft = if_abap_behv=>mk-off`, D6).
   - `FAILED` not initial → `ROLLBACK ENTITIES`; else `COMMIT ENTITIES RESPONSE OF <bo> FAILED ... REPORTED ...`; `sy-subrc <> 0 OR failed` → `ROLLBACK ENTITIES` (mandatory, spike v2).
   - Batch failed → re-run that batch **one element per MODIFY+COMMIT** to isolate the failing element; failing element → `ERROR` with `code` = `<msgid>/<msgno>` of the first `%msg` in `REPORTED` (else `SAP_ERROR`) and its text.
   - Success → items `SUCCESS` + `result` name/value pairs (KHPHSXTC reads system-assigned numbers back by UUID from `MAPPED` + SELECT).
   - `io_context->save_progress( iv_phase = <phase> it_items = mt_items )` after every batch.
4. Error policy (KHPHSXTC, D15): stop at the first element error; every still-`PENDING` item → `SKIPPED` with code `STOPPED` (msg 017); `save_progress`; return. Data committed before stays.
5. Return normally → engine computes `COMPLETED` / `COMPLETED_WITH_ERRORS` from the counters; any exception (any `cx_root`) → engine `ROLLBACK ENTITIES` + `FAILED` (code = `zcx_api_async->code`, else `INTERNAL_ERROR`).

```abap
  METHOD zif_api_async_processor~process.
    mt_items = it_items.
    mt_nodes = zcl_api_async_json=>parse( iv_payload ).
    " ... rebuild elements in submit order, re-check against SAP, raise zcx_api_async on mismatch ...
    DATA(lv_batch_size) = nmax( val1 = io_context->get_batch_size( ) val2 = 1 ).
    " LOOP over batches:
    "   MODIFY ENTITIES OF <bo> PRIVILEGED ... FAILED DATA(ls_failed) REPORTED DATA(ls_reported).
    "   IF ls_failed IS NOT INITIAL. ROLLBACK ENTITIES. -> single-element retry. ENDIF.
    "   COMMIT ENTITIES RESPONSE OF <bo> FAILED DATA(ls_commit_failed) REPORTED DATA(ls_commit_reported).
    "   IF sy-subrc <> 0 OR ls_commit_failed IS NOT INITIAL. ROLLBACK ENTITIES. -> single-element retry. ENDIF.
    "   set items SUCCESS / ERROR (+ result / error_code / error_message)
    "   io_context->save_progress( iv_phase = `<phase>` it_items = mt_items ).
  ENDMETHOD.

  METHOD zif_api_async_processor~get_result_selector.
    rv_selector = `<receiver selector>`.   " omit the method (DEFAULT IGNORE) for no envelope
  ENDMETHOD.
```

## 5. Config row (Fiori `ZAPI_FWK_CONFIG`, per client)

| Field | Value | Consumed by |
|---|---|---|
| `api_id` | the value CPI sends in `x-api-id` (KHPHSXTC on CUS: `KHPHSXTC_KYTA_to_S4`) | framework routing; engine `ApiId` |
| `direction` | `I` | `execute_inbound` |
| `active` | `X` | `execute_inbound` |
| `inbound_class` | `ZCL_IB_<API>` — must implement `ZIF_API_ASYNC_PROCESSOR`, else request `FAILED INVALID_PROCESSOR` | framework + engine `create_processor` (XCO guard) |
| `log_enable` | `X` (KHPHSXTC) | framework log |
| `batch_size` (`BatchSize`) | elements per business COMMIT; `0` → 20 | engine `get_batch_size` |
| `timeout` (`Timeout`) | max RUNNING seconds; `0` → 3600 | engine dispatcher (D26) |
| `api_group` | grouping | reporting |

`push_api_id` is **not** a config column: it is the handler constant passed to `submit` (`c_push_api_id`). The engine reads `BatchSize`/`Timeout` — the columns `Z_API_FWK` itself never consumes.

## 6. AUnit pattern (from `ZCL_IB_PS_STRUCT_LOAD` tests, 22 methods)

- `CLASS ltc DEFINITION DEFERRED.` + `CLASS zcl_ib_<api> DEFINITION LOCAL FRIENDS ltc.` to call private validation methods.
- `TEST-SEAM existing_request` around `find`; `TEST-INJECTION` sets `lv_exists` / `lv_existing_api` (empty injection = key unknown). Declare those variables **outside** the seam.
- `TEST-SEAM` around SELECTs on released SAP CDS views: CDS test doubles were **blocked** for the released PS views (ledger step 18). Test data in `CLASS-DATA` of the test class **PUBLIC section** — the injected code runs inside the class under test and must see it.
- Minimum cases: missing `x-request-id` → 400 `MISSING_HEADER`; `*` → 400 `INVALID_HEADER`; key of other API → 409 (target `x-request-id`); key resent same API → 200 even with invalid body; one case per validation code; forbidden/read-only field → `FORBIDDEN_FIELD`; `get_result_selector` value.
- [Inference] `process` can be unit-tested with a local double of `ZIF_API_ASYNC_CONTEXT` (the interface exists for that, per its ABAP Doc); KHPHSXTC has no such test — its EML path was verified only by CUS integration runs (MIN/AVG/MAX).
- After any engine change also run the engine AUnit (15 methods, 2026-12-03) and `ZCL_IB_ASYNC_CHECK_STATUS` (3).

## 7. Checklist

- [ ] TR + package (business package, not `Z_API_ASYNC`); names checked.
- [ ] `ZMC_<API>` with API-specific messages; generic ones reused from `ZMC_API_ASYNC`.
- [ ] Class implements the 3 interfaces; `if_http_service_extension` only delegates to `execute_inbound`.
- [ ] All validation (incl. read-only/forbidden fields and SAP existence checks) in `handle_request`; same mapping reused in `process`.
- [ ] Items: deterministic order, `PENDING`, `array`/`index` = client position; never reordered in `process`.
- [ ] Every business COMMIT checked; failed COMMIT/MODIFY → `ROLLBACK ENTITIES`; `save_progress` after each batch.
- [ ] Element errors in items; exceptions only for request-level failures, with a `code`.
- [ ] Choose `serial_key` so that conflicting requests never run in parallel.
- [ ] Selector decided with the receiver (or no `get_result_selector`).
- [ ] HTTP service + comm. scenario; CPI sends `x-api-id`; config row in each client; dispatcher job running there.
- [ ] AUnit green; [Skill: activation-guard] 3 gates per object; integration test: 202 → GET status → final status → callback `SENT` (evidence per §8/§11).
- [ ] Client document: headers, 202/200/400/409/500, status JSON, error codes, "resend with a new `x-request-id`" rule (see `KHPHSXTC_async_API_client_v1.0.md` as model).
