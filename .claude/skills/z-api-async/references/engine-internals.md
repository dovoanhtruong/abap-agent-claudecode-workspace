# Z_API_ASYNC — Engine Internals

Lifecycle, data model, chunk storage, recovery/timeout and the decision log. Source: mirror `projects/bmw-core-asyncapi/scratchpads/src/` (DEV, 2026-12-03) — wins over TS where they differ (conflicts listed at the end).

## 1. Public API of `ZCL_API_ASYNC_ENGINE`

| Member | Kind | Purpose |
|---|---|---|
| `submit( is_request ) → rs_result` | CLASS-METHOD, `RAISING zcx_api_async` | Store request `QUEUED` + chunks, one `COMMIT ENTITIES`; no job |
| `find( iv_request_id ) → ev_exists, ev_api_id` | CLASS-METHOD | Key lookup (`SELECT SINGLE ApiId FROM zi_api_async`) |
| `dispatch( ) → rv_count` | instance, `RAISING` | Dispatcher run: recovery, then schedule one job per pickable request |
| `get_status_json( iv_request_id, iv_with_items, iv_skip = 0, iv_top = 1000, iv_wrap ) → rv_json` | CLASS-METHOD | Status JSON; empty string when key unknown |
| `run( iv_request_id, iv_job_name, iv_job_count )` | instance, `RAISING` | Execute one request (called by the job) |
| `zif_api_async_context~save_progress / get_batch_size` | instance | Processor callback |
| Constants | `c_job_template = 'ZAPI_ASYNC_JOB_TMPL'`, `c_job_param = 'P_REQ'`, `c_dispatch_marker = '*'`, `c_default_batch = 20`, `c_default_timeout = 3600`, `c_lock_object = 'EZ_API_ASYNC'`, `c_max_top = 100000`; private `c_chunk_size = 1333`, `c_chunk_end` | |

## 2. Lifecycle step by step

### 2.1 Submit (inbound, comm. user)
1. `find`; existing → `existing( )`: same api_id (`to_upper`) → `is_duplicate = X` + stored status; other → `DUPLICATE_REQUEST_ID` (msg 025).
2. In-memory guard: `join_text( split_text( payload ) ) <> payload` → `INTERNAL_ERROR` "payload split check failed" (nothing stored).
3. One `MODIFY ENTITIES OF zi_api_async`: `CREATE` header (`%cid = 'REQ'`; `RequestId`, `ApiId`, `SerialKey`, `Status = QUEUED`, `CntTotal = lines( items )`, `ReceivedAt`, `PushApiId`, `ReqLen = strlen`, `ReqHash = sha256`) + `CREATE BY \_Payload` (REQ chunks of the body + one RES unit per item, `item_no` = 1-based index).
4. `COMMIT ENTITIES RESPONSE OF zi_api_async`; failure → `ROLLBACK ENTITIES` → re-`find` (race on the primary key) → duplicate/409, else `INTERNAL_ERROR` "create request failed".

### 2.2 Dispatcher (`ZCL_API_ASYNC_JOB`, `P_REQ` empty or `'*'`, business user, periodic)
1. `recover_aborted_jobs( )` (§4).
2. `SELECT` all `QUEUED`/`RUNNING` rows → `pick_to_dispatch`: a serial key is **taken** if it has a `RUNNING` request or a `QUEUED` request that already has a `JobName`; among the rest, sorted by `ReceivedAt, RequestId`, only the **oldest `QUEUED` request without job per key** is picked.
3. Per pick: `cl_apj_rt_api=>schedule_job( template ZAPI_ASYNC_JOB_TMPL, text "<ApiId> <RequestId>", start immediately, P_REQ = request id )` → `UPDATE JobName JobCount` → `commit( )` (job registration and header update in the same LUW). `cx_apj_rt` → `JOB_SCHEDULE_FAILED` (msg 020) with the real reason from `bapimsg` or `mv1..mv4` (the exception text alone is often generic).
4. A `zcx_api_async` out of `dispatch` → job raises `cx_apj_rt_content` (job shows failed in Application Jobs).

### 2.3 Run (`ZCL_API_ASYNC_JOB`, `P_REQ` = request id)
1. Job reads its own `jobname/jobcount` (`cl_apj_rt_api=>get_job_runtime_info`; not in a job → no stale check).
2. `read_request`; unknown → return. Job given and ≠ stored `JobName/JobCount` → return (stale job, e.g. superseded by a requeue).
3. Status `RUNNING` already → `finish( FAILED, JOB_RESTARTED, msg 018 )` + `push`, return (no resume: system-numbered objects would be duplicated). Any status other than `QUEUED` → return.
4. FIFO: an older `QUEUED` request with the same `SerialKey` exists, or `enqueue( )` on `EZ_API_ASYNC` (`SERIAL_KEY`, scope `no_update_program`) hits a foreign lock → `requeue( )` (`JobName/JobCount` cleared, `RequeueCount + 1`, commit) → next dispatcher run picks it again. `cx_abap_lock_failure` → exception.
5. `TRY`: `set_running` (`Status RUNNING`, `StartedAt`, commit) → `create_processor` (config `InboundClass` + `BatchSize`; XCO: class exists AND is in implementations of `ZIF_API_ASYNC_PROCESSOR`, else `INVALID_PROCESSOR` msg 019; `CREATE OBJECT ... TYPE (class)`) → `read_payload` (REQ text; `strlen <> ReqLen` or hash ≠ `ReqHash` → `PAYLOAD_CORRUPT`) → `mt_saved = read_units( RES )` → `lt_items = units_to_items( )` → `process( )` → `finish( COMPLETED | COMPLETED_WITH_ERRORS )`.
6. `CATCH cx_root`: `ROLLBACK ENTITIES`; code = `zcx_api_async->code` if set, else `INTERNAL_ERROR`; `finish( FAILED, code, get_text( ) )`.
7. `dequeue( )` (errors ignored — the lock also ends with the job session) → `push( )`.

Final status rule: `CntError = 0 AND CntSkipped = 0 AND pending = 0` → `COMPLETED`, else `COMPLETED_WITH_ERRORS`. Counters are those of the **last** `save_progress` — a processor that never calls it leaves all items `PENDING` → `COMPLETED_WITH_ERRORS`.

### 2.4 `save_progress( iv_phase, it_items )`
Recount SUCCESS/ERROR/SKIPPED from `it_items`; rewrite only items whose JSON differs from `mt_saved` (by table index = `ItemNo`); `UPDATE Phase CntSuccess CntError CntSkipped` + chunk writes → `commit( )`; then update `mt_saved` and `ms_request`. A failure raises `zcx_api_async` (`INTERNAL_ERROR`) → processor aborted → request `FAILED`.

### 2.5 `finish( iv_status, iv_error_code, iv_error_text )`
`Status`, `EndedAt`, `ErrorCode`, `ErrorPreview` (≤ 255 chars: 252 + `...`) on the header; full text replaces the `ERR` chunks; commit.

### 2.6 `push( )` (best effort, D3 no retry)
- `PushApiId` blank → nothing (PushStatus stays blank).
- Body = `get_status_json( with items, iv_top = CntTotal, iv_wrap = X )`; `NEW zcl_api_fwk( )->execute_api( iv_api_id = PushApiId, is_dynamic_request_value = { request_payload, header x-request-id }, iv_transaction_number = RequestId )`.
- HTTP 2xx: parse body; member `code` absent or `"0"` → `SENT`; else `FAILED`, error `code <c>: <message> <result>` (D23). Non-2xx → `FAILED`, error = `zcl_api_error_util_v4=>parse_error_json( )-message`. `zcx_api_fwk` `config_not_found`/`config_inactive` → `NOT_CONFIGURED`; other exceptions → `FAILED` with text.
- `UPDATE PushStatus PushAt PushHttpCode` + `PSH` chunks + `commit( )` — this commit also persists the Z_API_FWK outbound log (outbound log rides on the caller's LUW). Failures swallowed.

### 2.7 `get_status_json`
Members: `requestId`, `apiId`, `status`, `phase`, `counts{total,success,error,skipped,pending}` (pending = total − others), `receivedAt`/`startedAt`/`endedAt` (ISO UTC `YYYY-MM-DDThh:mm:ssZ`, empty string when initial), `error{code,message}` when `ErrorCode` is set (message = full `ERR` text), `items[]` when `iv_with_items` (RES units `ItemNo` `iv_skip+1 .. iv_skip+iv_top`). `iv_wrap = X` and processor selector non-empty → `{selector, lookup = RequestId, body = <status JSON>}`; processor not resolvable → plain JSON.

Item JSON (`item_to_json`): `{"array","index","status"[,"result":{name:"value",...}][,"error":{"code","message"}]}` — all `result` values are JSON strings.

## 3. Data model

### 3.1 `ZTB_API_ASYNC` / `ZI_API_ASYNC` (alias `AsyncRequest`)

| Field (CDS alias) | Type | Meaning |
|---|---|---|
| `request_id` (`RequestId`) key | char80 | client `x-request-id`, case kept; mandatory on create, read-only on update |
| `api_id` (`ApiId`) | char30 | config api_id; read-only on update |
| `serial_key` (`SerialKey`) | char100 | serialization key; read-only on update |
| `status`, `phase` | char25, char30 | §Status values in SKILL.md |
| `job_name`, `job_count` | char32, char8 | current APJ job (empty while waiting for the dispatcher) |
| `requeue_count` | int4 | times sent back to the dispatcher |
| `cnt_total/_success/_error/_skipped` | int4 | counters |
| `received_at`, `started_at`, `ended_at` | timestampl | UTC |
| `error_code`, `error_preview` | char30, char255 | request-level code + first 255 chars of `ERR` |
| `push_api_id`, `push_status`, `push_at`, `push_http_code` | char30, char15, timestampl, int4 | push outcome |
| `req_len`, `req_hash` | int4, char64 | length + SHA-256 hex of the request body; read-only on update |
| `zst_dbfooter` | include | `CreatedBy/At`, `LastChangedBy/At`, `LocalLastChangedBy/At` |

BDEF: managed, `strict ( 2 )`, `lock master`, `authorization master ( global )`, `etag master LocalLastChangedAt`, `association _Payload { create; }`.

### 3.2 `ZTB_API_ASYNC_I` / `ZI_API_ASYNC_I` (alias `AsyncPayload`, D28)

| Field | Type | Meaning |
|---|---|---|
| `request_id` key | char80 | parent |
| `payload_type` key | char3 | `REQ` / `RES` / `ERR` / `PSH` |
| `item_no` key | int4 | `RES`: 1-based item position; others `0` |
| `chunk_no` key | int4 | 1-based order within (`payload_type`, `item_no`) |
| `chunk_len` | int4 | real length incl. trailing blanks |
| `chunk` | sstring(1333) | text slice |

BDEF child: `lock/authorization/etag dependent by _Request`, `update; delete;`. No `LocalLastChangedAt` on the child (BDEF error: a dependent entity cannot repeat the etag master field name).

### 3.3 Chunk rules (D28)
- `split_text`: ≤ 1333 chars per chunk; every chunk except the last ends **after** a char of `c_chunk_end` (`0-9 A-Z a-z { } [ ] : , . " - _`) → never splits a UTF-16 surrogate pair (no released API to test surrogates); none found in the window → full 1333.
- `join_text`: concatenates and re-pads trailing blanks up to `chunk_len` (the DB may drop them).
- Engine never parses the request body: `REQ`/`ERR`/`PSH` = plain text split (`item_no 0`); `RES` = one engine-format item JSON per `item_no`.
- Rewrite plan (`plan_chunks`): same `chunk_no` → update, extra → create, surplus → delete; never delete + create the same key in one LUW.
- Integrity: submit split/join self-check; run length + SHA-256 (`cl_abap_message_digest=>calculate_hash_for_char`, `SHA256`) → `PAYLOAD_CORRUPT`.
- [Inference] Rows per request ≈ body/1333 + item count; no cleanup job exists (TS 18 trade-off: "cần dọn theo `received_at`", out of scope).

## 4. Recovery and timeout (D25, D26) — `recover_aborted_jobs`

For every `RUNNING` request **with `JobCount`** (LEFT OUTER JOIN `zi_api_config_h` for `Timeout`):
1. Limit = `Timeout > 0 ? Timeout : 3600`; `is_timed_out` = `StartedAt` set AND limit > 0 AND now > StartedAt + limit (exactly limit → not timed out).
2. `get_job_status` (TEST-SEAM `job_status`); ended = `cl_apj_rt_api=>status_failed / finished / warning / user_error / cancelled / deleted / skipped`, or `cx_apj_rt` = `cx_job_doesnt_exist`. Other `cx_apj_rt` (e.g. no authorization) → treated as not ended.
3. Not ended: timed out → `cancel_job` (errors ignored); **never** touch the request while its job may still write. `CONTINUE`.
4. Ended: re-read (still `RUNNING`?) → `finish( FAILED, JOB_TIMEOUT if timed out else JOB_ABORTED, msg 024 text )` + `push`; errors → retried next run.

Effects: closing delay ≈ limit + up to 2 dispatcher cycles. Items already `SUCCESS` stay; the rest stay `PENDING`. [Inference] A `RUNNING` request without `JobCount` (e.g. `run` called manually outside a job) is never recovered automatically. [Unverified] whether `cancel_job` kills a running work process immediately (TS 17.3 CUS test still TODO, 2026-12-03).

## 5. LUW rules inside the engine
- Every engine `MODIFY` goes through `assert_ok` (failed → `ROLLBACK ENTITIES` + `INTERNAL_ERROR` with the step name) and `commit( )` (`sy-subrc <> 0` → `ROLLBACK ENTITIES` + `INTERNAL_ERROR` "commit failed").
- The engine never keeps uncommitted `ZI_API_ASYNC` changes while the processor commits business data: `set_running`, each `save_progress`, `finish`, `push` commit on their own.

## 6. Decision log (TS `TS_ASYNC_ENGINE_ZPS_STRUCT_LOAD.md` §1; detail sections in brackets)

| ID | Decision (one line) | TS section |
|---|---|---|
| D1 | One api_id + own handler class per async API; validate synchronously, `submit`, 202; `ZCL_API_FWK` unchanged | §1, §2 |
| D2 | Background execution via Application Jobs | §1, §6.4 |
| D3 | Push result once at the end, no retry | §6.5 |
| D4 | Item results as JSON on the header (`response_payload`) — **superseded by D28** | §4.1 |
| D5 | Handler class is also the processor; engine resolves it from config `InboundClass` | §5.3 |
| D6 | KHPHSXTC creates PS data via EML `PRIVILEGED`, active (`%is_draft = mk-off`) | §7.3 |
| D7 | `Z_API_ASYNC` = engine + shared parts only; APIs in their business package; no engine → business dependency | §1 |
| D8 | Same `serial_key` → run one after another in arrival order | §4.4 |
| D9 | One shared GET status api_id `ZAPI_ASYNC_STATUS` | §8 |
| D10 | KHPHSXTC: any field the API create and EML both support, mapped by name incl. `YY1_*`; unknown → 400 | §5.5 |
| D11 | KHPHSXTC: max 10,000 elements per request | §7.2 |
| D12 | Batch of N elements per COMMIT, N = config `BatchSize` (default 20); failed batch → rollback → element by element | §7.3 |
| D13 | Each API has its own HTTP service; class implements `IF_HTTP_SERVICE_EXTENSION` delegating to `execute_inbound`; `x-api-id` still sent | §9 |
| D14 | Client `x-request-id` is the key, unique across all async APIs; resend same API → 200, other API → 409 | §6.2, §13 |
| D15 | No `x-on-error`; always stop at the first element error; rest `SKIPPED`/`STOPPED`; committed data kept | §7.3, §13 |
| D16 | One APJ job per request scheduled in `submit` — **superseded by D19** | §1 |
| D17 | Core keeps generic messages/codes only; API-specific ones in the API package (`ZMC_KHPHSXTC`, `cs_code`); `detail( iv_msgid )` | §4.7, §14 |
| D18 | One shared outbound push `ZAPI_ASYNC_NOTI` (scenario `ZCS_API_ASYNC`) for all async APIs | §9 |
| D19 | `submit` stores `QUEUED` only; periodic dispatcher job (business user) schedules one job per request (comm. user gets `APJ_RT/075`) | §15 |
| D20 | `sapJobId` removed from every response; job name/count kept in the table | §1 (ledger "D20") |
| D21 | Push envelope built by `build_push_payload` — **superseded by D22** | §1 |
| D22 | Envelope `{selector, lookup, body}` built by the engine (`get_status_json( iv_wrap )`) for GET status 200 + callback; selector per API via `get_result_selector` | §1 |
| D23 | Push 2xx with body `code` ≠ `"0"` → `FAILED` | §1 |
| D24 | GET status without paging; all items (technical cap `c_max_top` 100,000) | §1 |
| D25 | Dispatcher fails `RUNNING` requests whose job ended (`JOB_ABORTED`); KHPHSXTC `CompanyCode` compare + read-only fields → `FORBIDDEN_FIELD` | §16 |
| D26 | `RUNNING` longer than config `Timeout` (default 3600 s) → dispatcher cancels job → next run `FAILED JOB_TIMEOUT` | §17 |
| D27 | KHPHSXTC selector → `kyta_bmw_sap_async_result` | §17 (17.5) |
| D28 | 4 STRING fields → chunk table `ZTB_API_ASYNC_I` + `error_preview`, `req_len`, `req_hash`; `PAYLOAD_CORRUPT` | §18 |

## 7. Known TS-vs-source differences (source wins)
- TS §2/§6.2/§6.3 still describe job scheduling inside `submit` and requeue "+300 s" → replaced by D19 (dispatcher; requeue = clear job fields).
- TS §5.2 `ty_submit_result-sap_job_id` → removed (D20). TS §5.1 lists textids 003/019/020/024 only → source also has `duplicate_request_id` 025.
- TS §8 `$skip/$top` on GET status → removed (D24). TS D22 selector `kyta_bmw_khph_sap_result` → `kyta_bmw_sap_async_result` (D27).
- TS §16.2 says `is_job_ended` uses `IF_APJ_RT_TYPES=>cs_job_status`; source/ledger use `cl_apj_rt_api=>status_*` (`IF_APJ_RT_TYPES` not released).
- TS §18.4 says `read_request` selects an explicit field list; source still uses `SELECT SINGLE *` (also in `get_status_json`).
- TS §6.4 `P_REQ` mandatory; class `get_parameters` says `mandatory_ind = abap_false`, but the catalog stored it as mandatory (cannot be changed) → hence the `'*'` marker.
- Interface/type comments still mention `RESPONSE_PAYLOAD` (`ZIF_API_ASYNC_CONTEXT`, `cs_item_status`) and the `ZCL_IB_PS_STRUCT_LOAD` comment "engine commits request row + job in one LUW" predates D19.
