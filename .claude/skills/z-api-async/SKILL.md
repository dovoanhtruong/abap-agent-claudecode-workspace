---
name: z-api-async
version: 0.1
description: Usage contract for the generic ASYNCHRONOUS inbound-API engine in package Z_API_ASYNC (built on the Z_API_FWK framework, SAP BTP ABAP / S/4HANA Cloud) — how a partner POST is validated synchronously and stored as QUEUED by ZCL_API_ASYNC_ENGINE=>submit (HTTP 202), how the periodic dispatcher application job (ZCL_API_ASYNC_JOB, P_REQ '*') hands each request to its own APJ job, how run serializes per serial key (lock EZ_API_ASYNC), calls the API's processor (ZIF_API_ASYNC_PROCESSOR~process) in batches with io_context->save_progress, finishes with COMPLETED / COMPLETED_WITH_ERRORS / FAILED, pushes the result once through outbound ZAPI_ASYNC_NOTI (envelope selector/lookup/body), and how the generic GET status API (ZCL_IB_ASYNC_CHECK_STATUS, api_id ZAPI_ASYNC_STATUS) answers; plus the request BO ZI_API_ASYNC, the chunk table ZTB_API_ASYNC_I (REQ/RES/ERR/PSH), job recovery (JOB_ABORTED), timeout (JOB_TIMEOUT), error codes and the ZMC_API_ASYNC message class. Use this skill INSTEAD of re-reading the Z_API_ASYNC source whenever a task builds a NEW async API (new processor/handler class on this engine), debugs a stuck/failed async request, reads ZTB_API_ASYNC state, explains engine behavior to a client, or changes the engine itself. Triggers include "async API", "asynchronous API", "Z_API_ASYNC", "ZCL_API_ASYNC_ENGINE", "ZIF_API_ASYNC_PROCESSOR", "save_progress", "dispatcher job", "x-request-id", "GET status", "requestId", "callback", "push result", "ZAPI_ASYNC_NOTI", "JOB_ABORTED", "JOB_TIMEOUT", "PAYLOAD_CORRUPT", "request stuck RUNNING", "QUEUED"; Vietnamese triggers "API bất đồng bộ", "xử lý bất đồng bộ", "request chạy nền", "job nền", "job điều phối", "tạo API async mới", "thêm API vào engine async", "tra trạng thái request", "GET status", "callback/push kết quả", "request bị kẹt RUNNING", "request FAILED". For a plain synchronous inbound/outbound API on Z_API_FWK use z-api-fwk; for communication scenario/arrangement setup use btp-abap-environment.
---

# Z_API_ASYNC — Async Inbound-API Engine Usage

Generic engine that turns a slow inbound API on `Z_API_FWK` into: **synchronous validation → 202 → background job → result push + GET status**. This skill is the canonical contract — **do not re-read the `Z_API_ASYNC` package source for routine work**; everything an API author or debugger needs is here and in the 3 references.

> **Source of truth**: live-equivalent source mirror `projects/bmw-core-asyncapi/scratchpads/src/` (synced from DEV 2026-12-03, after TS D28 step 18.6) + TS `TS_ASYNC_ENGINE_ZPS_STRUCT_LOAD.md` D1–D28 + build ledger. Where TS and source disagree the source was taken. The engine may evolve — if observed behavior contradicts this skill, re-read the specific object in the system, trust the system, then propose a patch to this skill (rule §14).
>
> **D28 complete (2026-12-03)**: the 4 former STRING fields (`request_payload`, `response_payload`, `error_message`, `push_error`) were dropped from `ZTB_API_ASYNC`, `ZI_API_ASYNC` and its BDEF (TS step 18.6); all texts live in `ZTB_API_ASYNC_I`. Requests created before D28 have no chunks — GET status returns empty `items` and an empty error message for them.

## Object map

| Object | Type | Owner | Role |
|---|---|---|---|
| `ZCL_API_ASYNC_ENGINE` | CLAS | engine | `submit`, `find`, `dispatch`, `run`, `get_status_json`; implements `ZIF_API_ASYNC_CONTEXT` |
| `ZCL_API_ASYNC_JOB` | CLAS | engine | APJ class (`IF_APJ_DT/RT_EXEC_OBJECT`), parameter `P_REQ` (C80, lowercase): `'*'`/empty → `dispatch( )`, else → `run( )` |
| `ZIF_API_ASYNC_PROCESSOR` | INTF | contract | `process( iv_request_id, iv_payload, it_items, io_context )` + optional `get_result_selector( )` (DEFAULT IGNORE) |
| `ZIF_API_ASYNC_CONTEXT` | INTF | contract | `save_progress( iv_phase, it_items )`, `get_batch_size( )` — engine implements; interface so processors are unit-testable |
| `ZIF_API_ASYNC_TYPES` | INTF | contract | `cs_status`, `cs_item_status`, `cs_push_status`, `cs_payload_type`, `cs_code`, `c_message_class`, `ty_request_id` (C80), `ty_item`/`tt_item`, `ty_submit_request`/`_result`, `ty_error_detail`/`tt_error_detail` |
| `ZCX_API_ASYNC` | CLAS | engine | `cx_static_check`; attribute `code` = symbolic client code; textids `invalid_json` 003, `invalid_processor` 019, `job_schedule_failed` 020, `internal_error` 024, `duplicate_request_id` 025 |
| `ZCL_API_ASYNC_JSON` | CLAS | shared util | sXML-based reader (`parse`/`children`/`child`, node table) + writer (`str`/`int`/`obj`/`arr`/`escape_text`) + `build_error` (OData-V4-style body with symbolic code) |
| `ZCL_API_ASYNC_FIELD_MAPPER` | CLAS | shared util | `map(...)` JSON object → EML create row by name (case-insensitive) + `%control`; `detail(...)` error detail from a T100 message (`iv_msgid` default `ZMC_API_ASYNC`) |
| `ZTB_API_ASYNC` | TABL | engine | Request header, key `request_id` char80 (= client `x-request-id`) |
| `ZTB_API_ASYNC_I` | TABL | engine | Text chunks (D28): key `request_id`+`payload_type`+`item_no`+`chunk_no`, `chunk` sstring(1333) |
| `ZI_API_ASYNC` / `ZI_API_ASYNC_I` | DDLS + BDEF | engine | Managed BO, root `AsyncRequest` + child `AsyncPayload` (composition `_Payload`); behavior pool `ZBP_I_API_ASYNC` (global auth = allowed, `shortcut:` comment) |
| `ZTB_API_ASYNC_LK` + `EZ_API_ASYNC` | TABL + ENQU | engine | Lock base table (no data) + lock object, mode E, parameter `SERIAL_KEY` |
| `ZMC_API_ASYNC` | MSAG | engine | Generic messages 001–025 (008–011/015/016/023 obsolete, still present) |
| `ZAPI_ASYNC_JOB_CAT` / `ZAPI_ASYNC_JOB_TMPL` / `ZAPI_ASYNC_DISPATCH_TMPL` | SAJC / SAJT | engine | Job catalog (P_REQ stored as mandatory) / per-request template / dispatcher template (`P_REQ = *`) |
| `ZCL_IB_ASYNC_CHECK_STATUS` + HTTP `ZIB_ASYNC_CHECK_STATUS` | CLAS + HTTP | engine | Generic GET status handler, config `api_id` `ZAPI_ASYNC_STATUS`; scenario `ZCS_API_ASYNC` |
| `ZCS_API_ASYNC` / `ZOB_ASYNC_NOTI_REST` | SCO1 / outbound service | engine | Comm. scenario for status inbound + callback outbound; config `api_id` `ZAPI_ASYNC_NOTI` (direction O) shared by all async APIs (D18) |
| `ZCL_IB_PS_STRUCT_LOAD` (pkg `ZKHPHSXTC`) + HTTP `ZIB_KHPHSXTC` | CLAS + HTTP | **API** | First real API (KHPHSXTC project structure load) — the worked example; own message class `ZMC_KHPHSXTC` |

**Package rule (D7, D17)**: `Z_API_ASYNC` holds only the engine + generic parts and must not depend on any business package. Each API lives in its business package with its own handler class, HTTP service, message class and API-specific codes.

## Lifecycle in one screen

```
POST (own HTTP service, header x-api-id + x-request-id) → ZCL_API_FWK->execute_inbound
  → <API handler>~handle_request: headers → find() → parse+validate → build items (PENDING)
  → ZCL_API_ASYNC_ENGINE=>submit → EML create header QUEUED + REQ/RES chunks → COMMIT → 202
Dispatcher job (business user, periodic; ZAPI_ASYNC_DISPATCH_TMPL, P_REQ='*')
  → dispatch: recover_aborted_jobs (D25/D26) → pick_to_dispatch → 1 APJ job per request (ZAPI_ASYNC_JOB_TMPL)
Request job → run: stale-job check → RUNNING already? → FAILED JOB_RESTARTED
  → FIFO per serial_key + enqueue EZ_API_ASYNC (busy → requeue) → set_running
  → create_processor (config InboundClass, XCO guard) → read_payload (len+SHA-256) → processor->process
       per batch: business COMMIT/ROLLBACK → io_context->save_progress(phase, items)
  → finish COMPLETED / COMPLETED_WITH_ERRORS (or FAILED on any exception) → dequeue → push (once, no retry)
GET status (?requestId=) → ZCL_IB_ASYNC_CHECK_STATUS → get_status_json(with items, wrap) → 200 / 400 / 404
```

Details, state machine, D-decision table: [references/engine-internals.md](references/engine-internals.md).

## Status values (from `ZIF_API_ASYNC_TYPES`)

| Kind | Values |
|---|---|
| Request `Status` | `QUEUED` → `RUNNING` → `COMPLETED` (error = 0, skipped = 0, pending = 0) / `COMPLETED_WITH_ERRORS` (otherwise) / `FAILED` (request-level failure) |
| Item `status` | `PENDING` / `SUCCESS` / `ERROR` / `SKIPPED` |
| `PushStatus` | blank (no push api id) / `SENT` / `FAILED` / `NOT_CONFIGURED` (push config missing or inactive) |
| `PayloadType` (chunk) | `REQ` request body · `RES` one item JSON per `ItemNo` · `ERR` request error text · `PSH` push error text |
| `Phase` | free text set by the processor via `save_progress( iv_phase )` (KHPHSXTC: array name) |

## Processor contract (what a new API implements)

```abap
INTERFACE zif_api_async_processor PUBLIC.
  METHODS process
    IMPORTING iv_request_id TYPE zif_api_async_types=>ty_request_id
              iv_payload    TYPE string                        " request body exactly as received
              it_items      TYPE zif_api_async_types=>tt_item  " items built at submit, PENDING, processing order
              io_context    TYPE REF TO zif_api_async_context
    RAISING   zcx_api_async.
  METHODS get_result_selector DEFAULT IGNORE                   " non-empty → envelope {selector, lookup, body} (D22)
    RETURNING VALUE(rv_selector) TYPE string.
ENDINTERFACE.
```

Rules (interface ABAP Doc + engine code):
- The processor **owns its business LUW per batch**: `COMMIT ENTITIES` + check `sy-subrc`/`FAILED`; on failure `ROLLBACK ENTITIES`; only then `io_context->save_progress( )` (it opens its own EML on `ZI_API_ASYNC` and COMMITs).
- Element errors go into the items (`status = ERROR`, `error_code`, `error_message`) — **never** an exception. Raise `ZCX_API_ASYNC` (with `code`) only for a request-level failure → engine `ROLLBACK ENTITIES` + `FAILED` with that code.
- Item positions are fixed: `save_progress` maps `it_items` by table index to `ItemNo` — never reorder, add or remove items inside `process`.
- Batch size: `io_context->get_batch_size( )` = config `BatchSize` of the api_id, `<= 0` → 20 (`c_default_batch`).
- Stop-at-first-error (D15) is the KHPHSXTC policy implemented in the processor, not enforced by the engine. [Inference] another API may choose a different policy; the final status is computed only from the counts.

The same class also implements `ZIF_API_INBOUND_HANDLER` (D5) and `IF_HTTP_SERVICE_EXTENSION` (D13). Step-by-step build, template, config rows, checklist, AUnit pattern: **[references/new-api-guide.md](references/new-api-guide.md)**.

## Submit contract (`ZCL_API_ASYNC_ENGINE=>submit`)

Input `ty_submit_request`: `api_id` (= `iv_api_id` of the handler), `request_id` (= `x-request-id`), `serial_key` (requests with the same key run one at a time, FIFO by `ReceivedAt`; KHPHSXTC = project), `request_payload` (raw body), `push_api_id` (blank = no push; shared value `ZAPI_ASYNC_NOTI`), `items` (initial items, `PENDING`).

| Situation | Result |
|---|---|
| New key | header `QUEUED` + chunks committed; `rs_result-status = QUEUED` → handler answers **202** |
| Key exists, same api_id (case-insensitive) | nothing created; `is_duplicate = X`, current status → handler answers **200** |
| Key exists, other api_id | `ZCX_API_ASYNC` code `DUPLICATE_REQUEST_ID` (msg 025) → **409** |
| Create/commit fails | `ROLLBACK ENTITIES`; re-`find` (parallel race) → duplicate/409, else `INTERNAL_ERROR` → **500** |

`submit` schedules **no job** (D19): the inbound communication user cannot schedule APJ jobs (`APJ_RT/075`).

## Client-facing contract (shared by every async API)

- Headers: `x-request-id` mandatory, ≤ 80 chars, never `*` (dispatcher marker); key is unique across **all** async APIs (D14). `x-api-id` still required (framework routing, D13).
- Error body: `zcl_api_async_json=>build_error` → `{"error":{"code":<SYMBOLIC>,"message":...,"details":[{code,message,target}]}}` (symbolic code, not `MSGID/NNN`).
- GET status 200 and the callback body are the **same** `get_status_json( iv_with_items = X, iv_wrap = X )`; envelope only when the processor returns a selector (KHPHSXTC: `kyta_bmw_sap_async_result`, D27). 400/404 of GET status and every POST response are never wrapped (D22). No paging (D24).
- Callback: once at the end, header `x-request-id`; 2xx + body `code` absent or `"0"` → `SENT`; 2xx + other `code` → `FAILED` with `code <c>: <message> <result>` (D23); non-2xx → `FAILED`. No retry (D3).

Status JSON shape, error code table, HTTP matrix: [references/operations-debug.md](references/operations-debug.md).

## Sharp edges (top ones — full list with sources in operations-debug)

1. **A dump in the job is not caught** (e.g. `BEHAVIOR_READONLY_FIELD` from EML with a read-only field): request stays `RUNNING` and blocks its serial key until the dispatcher's `recover_aborted_jobs` sets `FAILED JOB_ABORTED` (D25). Validate read-only/forbidden fields synchronously in the handler (`it_forbidden`).
2. **Failed `COMMIT ENTITIES` must be followed by `ROLLBACK ENTITIES`**, otherwise the failed instance poisons every later COMMIT in the job (spike v2). Check `sy-subrc`, not only `RESPONSE OF <one BO>`.
3. **Late-save errors** (e.g. demand material) surface only at COMMIT, not in `FAILED` of MODIFY → retry the failed batch element by element to isolate the culprit.
4. **Job restarted while RUNNING → `FAILED JOB_RESTARTED`**, no resume: system-numbered objects would be duplicated.
5. **Engine method `find` vs. built-in `find( )`**: inside `ZCL_API_ASYNC_ENGINE` a functional call `find( ... )` resolves to the class method, and the chunk splitter uses built-in `contains( val = ... sub = ... )` rather than `find( val = ... )`. Verified 2026-12-03 (D28 build): a draft calling `find( val = ... sub = ... )` inside the engine failed the server syntax check with "formal parameter VAL does not exist" — the class method shadows the built-in, so engine code uses `contains( )` instead. From outside always call `zcl_api_async_engine=>find( ... )`.
6. **`ZCL_API_ASYNC_JOB` is not unit-testable** (APJ); the real EML path of a processor is only testable on a system with business data (CUS) — plan integration tests.

## Which reference to read (progressive disclosure)

- Building a **new async API** (handler + processor, config, HTTP service, AUnit): [references/new-api-guide.md](references/new-api-guide.md).
- Changing the **engine** or explaining its behavior in depth (lifecycle, dispatcher, recovery/timeout, chunk storage D28, decisions D1–D28): [references/engine-internals.md](references/engine-internals.md).
- **Debugging / operating** a request (fields to query, status JSON, error codes, FAILED handling, lessons, CUS/DEV notes): [references/operations-debug.md](references/operations-debug.md).

Read only the reference the task needs.

## Boundaries

- Synchronous inbound/outbound API, `execute_inbound`/`execute_api`, config app `ZAPI_FWK_CONFIG`, log app `ZAPI_FWK_LOG` → [Skill: z-api-fwk]. This engine sits on top of it (routing, logging, outbound push).
- Communication scenario/arrangement/system, HTTP service exposure, IAM apps → [Skill: btp-abap-environment] / [Skill: authorization-iam]. New object names → [Skill: naming-convention] (observed: handlers `ZCL_IB_*`, HTTP services `ZIB_*`). RAP/EML questions → [Skill: rap]. Test design → [Skill: abap-unit-testing]. Minimal code → [Skill: lean-abap].
- Governance floor unchanged: Z/Y objects only, TR + Package before any create/modify (§2), [Skill: activation-guard] after every mutation (§5), evidence-based claims (§8). Engine changes are shared by every async API — run the AUnit of every class in `Z_API_ASYNC` **and** of every processor (ripple, Gate 3).
