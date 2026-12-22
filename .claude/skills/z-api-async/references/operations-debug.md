# Z_API_ASYNC — Operations & Debugging

How to read a request's state, what each error code means and what to do, plus the lessons recorded during the KHPHSXTC build (ledger `scratchpad_inbound_ZPS_STRUCT_LOAD.md`, plan §9, TS §16–18). Read-only analysis on business data (§2); never "fix" a request by direct table writes (§3) — the engine BO is written only by the engine.

## 1. Reading request state

Query the CDS views, not the tables:

```sql
SELECT RequestId, ApiId, SerialKey, Status, Phase, JobName, JobCount, RequeueCount,
       CntTotal, CntSuccess, CntError, CntSkipped,
       ReceivedAt, StartedAt, EndedAt, ErrorCode, ErrorPreview,
       PushApiId, PushStatus, PushAt, PushHttpCode, ReqLen, ReqHash
  FROM zi_api_async
 WHERE RequestId = '<x-request-id>'          -- case-sensitive key
```

| Question | Fields |
|---|---|
| Waiting for the dispatcher? | `Status = QUEUED` and `JobName` initial |
| Handed to a job? | `QUEUED` + `JobName/JobCount` set → job not started yet or about to requeue |
| Was it requeued (serial key busy)? | `RequeueCount > 0` |
| Progress | `Phase`, `CntSuccess/CntError/CntSkipped` vs `CntTotal` (pending = rest) |
| Why FAILED | `ErrorCode` + `ErrorPreview` (255 chars); full text = `ZI_API_ASYNC_I` `PayloadType = 'ERR'` |
| Callback outcome | `PushStatus`, `PushHttpCode`, `PushAt`; error text = chunks `PayloadType = 'PSH'`; full exchange in `ZAPI_FWK_LOG` (api_id `ZAPI_ASYNC_NOTI`, trans_num = RequestId) if its `log_enable` is set |
| Per-item result | chunks `PayloadType = 'RES'` ordered by `ItemNo, ChunkNo` — easiest via the GET status API (all items, joined) |
| Same-key queue | `SELECT ... WHERE SerialKey = '<key>' AND Status IN ('QUEUED','RUNNING') ORDER BY ReceivedAt` |

Chunk text = concatenation of `Chunk` padded with blanks to `ChunkLen`. On CUS the ADT data preview of the chunk table was refused for lack of `S_DEVELOP` (2026-12-03) — read via the GET status API instead.

The job itself: app **Application Jobs**, job text `<ApiId> <RequestId>`; dispatcher jobs use template `ZAPI_ASYNC_DISPATCH_TMPL`.

## 2. HTTP matrix (client side)

| API | HTTP | When | Body |
|---|---|---|---|
| POST (business API) | 202 | accepted, stored `QUEUED` | API-defined, at least `requestId`, `status` |
| | 200 | `x-request-id` already used by this API | status JSON without items, not wrapped |
| | 200 | parallel identical request won the `submit` race (`is_duplicate`) | same body shape as 202 (KHPHSXTC) |
| | 400 | header / JSON / validation error — nothing stored | `{"error":{"code","message","details":[{code,message,target}]}}` |
| | 409 | key used by another async API | `DUPLICATE_REQUEST_ID` |
| | 500 | other `zcx_api_async` (e.g. `INTERNAL_ERROR`) | `build_error` |
| GET status `?requestId=` | 200 | found | status JSON with **all** items, wrapped `{selector, lookup, body}` when the API has a selector |
| | 400 | `requestId` missing (parameter name case-insensitive) | `MISSING_PARAMETER` (msg 014, target `requestId`) |
| | 404 | unknown key (incl. requests rejected with 400 — never stored; keys > 80 chars) | `NOT_FOUND` (msg 013) |

Status JSON (`body` part; values illustrative):
```json
{ "requestId": "<x-request-id>", "apiId": "<api_id>", "status": "COMPLETED_WITH_ERRORS", "phase": "<phase>",
  "counts": { "total": 3, "success": 1, "error": 1, "skipped": 1, "pending": 0 },
  "receivedAt": "2026-12-01T10:25:41Z", "startedAt": "2026-12-01T10:28:36Z", "endedAt": "2026-12-01T10:28:44Z",
  "error": { "code": "<only when ErrorCode set>", "message": "<full ERR text>" },
  "items": [
    { "array": "<array>", "index": 0, "status": "SUCCESS", "result": { "<name>": "<value>" } },
    { "array": "<array>", "index": 1, "status": "ERROR",   "error": { "code": "<msgid>/<msgno>", "message": "..." } },
    { "array": "<array>", "index": 2, "status": "SKIPPED", "error": { "code": "STOPPED", "message": "Not processed: processing stopped at the first error" } } ] }
```

## 3. Error codes (`ZIF_API_ASYNC_TYPES=>cs_code`, messages `ZMC_API_ASYNC`)

| Code | Msg | Where | Meaning → action |
|---|---|---|---|
| `MISSING_HEADER` / `INVALID_HEADER` | 001 / 002 | POST 400 | `x-request-id` missing / > 80 chars or `*` |
| `INVALID_JSON` | 003 | POST 400 | body not parseable / root not an object |
| (summary) | 004 | POST 400 | "Request contains &1 invalid element(s)"; `error.code` = first detail code |
| `REQUEST_TOO_LARGE` | 005 | POST 400 | over the API's element limit |
| `UNSUPPORTED_FIELD` / `FORBIDDEN_FIELD` | 006 / 007 | POST 400 | unknown member or navigation / key or read-only field |
| `INVALID_VALUE` | 012 | POST 400 | conversion or rule failure |
| `NOT_FOUND` / `MISSING_PARAMETER` | 013 / 014 | GET 404 / 400 | |
| `STOPPED` | 017 | item `SKIPPED` | not processed because processing stopped at the first error |
| `JOB_RESTARTED` | 018 | `FAILED` | job restarted while `RUNNING`; no resume → check created data manually, resend only what is missing with a **new** key |
| `INVALID_PROCESSOR` | 019 | `FAILED` | config `InboundClass` missing / not found / not implementing `ZIF_API_ASYNC_PROCESSOR` → fix config in that client, resend with new key |
| `JOB_SCHEDULE_FAILED` | 020 | dispatcher job fails | `schedule_job` refused; text carries `bapimsg` or `mv1..mv4` (e.g. `APJ_RT/075` = user not authorized to schedule). [Inference from code] the request stays `QUEUED` without job and later picks in the same run are skipped until the next run |
| `EMPTY_REQUEST` / `MISSING_FIELD` | 021 / 022 | POST 400 | |
| `INTERNAL_ERROR` | 024 | 500 / `FAILED` | engine EML/commit/lock failure (step name in text), or any non-`zcx_api_async` exception in `process` |
| `JOB_ABORTED` | 024 text | `FAILED` | job ended (dump/cancel) while `RUNNING`; set by the dispatcher. Typical root cause: uncatchable dump in EML (e.g. read-only field). Items `SUCCESS` are in SAP; resend the rest with a new key |
| `JOB_TIMEOUT` | 024 text | `FAILED` | `RUNNING` longer than config `Timeout` (default 3600 s); job cancelled. Same resend rule |
| `PAYLOAD_CORRUPT` | 024 text | `FAILED` | stored body length/SHA-256 ≠ received; processor not called. Also expected for requests stored before D28 step 18.4 (no `REQ` chunks) |
| `DUPLICATE_REQUEST_ID` | 025 | POST 409 | |
| `SAP_ERROR` | — | item `ERROR` | SAP rejected the element without a message (KHPHSXTC `first_message`) |
| `<msgid>/<msgno>` | — | item `ERROR` | T100 key of the first `%msg` in `REPORTED` |
| API-specific | API msg class | POST 400 / items | KHPHSXTC: `PARENT_NOT_FOUND`, `DUPLICATE_ELEMENT`, `ELEMENT_EXISTS`, `MULTIPLE_PROJECTS` (`ZMC_KHPHSXTC`) |

Resend rule (client doc §5): a known key is never re-run (200 + old status). Systems that assign numbers on create (KHPHSXTC milestones/demands) duplicate data if a whole request is resent — resend only the not-yet-created part with a new `x-request-id`.

## 4. Troubleshooting

| Symptom | Check | Cause / fix |
|---|---|---|
| Stays `QUEUED`, no `JobName` | dispatcher job history | dispatcher not scheduled/running in this client, or same serial key has a `RUNNING` / job-assigned request (by design), or dispatcher failing on `JOB_SCHEDULE_FAILED` |
| `QUEUED` with growing `RequeueCount` | other request on the same `SerialKey`; lock `EZ_API_ASYNC` | older `QUEUED` request of the key or foreign lock → requeued each run (by design) |
| Stays `RUNNING` | job status in Application Jobs; `StartedAt` vs `Timeout` | job still working (large requests slow down with project size) or job ended and the dispatcher has not run since → next run sets `JOB_ABORTED`/`JOB_TIMEOUT` |
| `FAILED INVALID_PROCESSOR` | config row of `ApiId` in this client | wrong/deleted class name |
| GET status 500 | config `ZAPI_ASYNC_STATUS` | `inbound_class` points to a non-existing class (risk recorded 2026-12-01 when the old status class was deleted while CUS config still referenced it) |
| `PushStatus NOT_CONFIGURED` | config `ZAPI_ASYNC_NOTI` | missing/inactive in this client |
| `PushStatus FAILED`, HTTP 2xx | `PSH` text `code <c>: ...` | receiver business error on HTTP 200 (D23); seen: Kyta `code 14` (requestId not alphanumeric ≤ 64 → client rule), `code 01: Selector not found` (wrong selector → D27) |
| `PushStatus FAILED`, HTTP 500 | `ZAPI_FWK_LOG` for `ZAPI_ASYNC_NOTI` (set `log_enable = X` first — blank logs no body) | seen 2026-12-01: receiver answered 500 to an unwrapped body ([Inference] in the ledger: missing envelope, fixed by D21/D22) |
| 400/409 text empty | `ZMC_API_ASYNC` / API message class | message number missing in that class (e.g. 025 before it was added) |
| Lock FM error "No table can be locked" | lock object mode | lock object created without lock mode; must be `E` |

## 5. Lessons learned (with source)

| # | Lesson | Source |
|---|---|---|
| L1 | Inbound comm. user cannot schedule APJ (`APJ_RT/075`: user type check + `S_START` SAJC for the job user) → dispatcher job under a business user | ledger Verify MIN1 #2, D19 |
| L2 | Failed `COMMIT ENTITIES` must be followed by `ROLLBACK ENTITIES` or every later COMMIT in the session fails; check `sy-subrc`, not only `RESPONSE OF` one BO | plan §9.1 (spike v2) |
| L3 | COMMIT is all-or-nothing per LUW → batch + element-by-element retry of a failed batch | plan §9.1–9.2 |
| L4 | Some errors only appear at COMMIT (late save), not in MODIFY `FAILED` | plan §9.1 |
| L5 | Batching dominates speed (1 commit/object ≈ 10× slower for milestones); default batch 20 | plan §9.2 |
| L6 | Numeric material in external format is rejected → ALPHA conversion (mapper: `MATERIAL` length 18) | plan §9.1–9.2, TS §5.5 |
| L7 | Key-user fields `YY1_*` exist only in some clients → never hard-code; map by name | plan §9.3, TS D10 |
| L8 | A read-only field in an EML CREATE dumps `BEHAVIOR_READONLY_FIELD` (not catchable) → validate in the handler; dispatcher recovery D25 | TS D25, ledger D25 |
| L9 | Job restarted while `RUNNING` → `FAILED JOB_RESTARTED`, never re-run | TS §6.3 |
| L10 | `cx_apj_rt` text is often generic ("An exception was raised"); real reason in `bapimsg` / `mv1..mv4` | ledger Verify MIN1 #1 |
| L11 | Job catalog parameter `mandatory` cannot be changed after creation → dispatcher marker `P_REQ = '*'`, rejected as `x-request-id` | ledger D19 bổ sung |
| L12 | BDEF: a dependent entity cannot carry a field with the same name as the etag master field (`LocalLastChangedAt`) | TS §18.6, ledger 18.3 |
| L13 | CDS test doubles blocked for released PS views → `TEST-SEAM` + PUBLIC test-class data for `TEST-INJECTION` | ledger step 18, "Kỹ thuật deploy" |
| L14 | `IF_APJ_RT_TYPES` not released → use `cl_apj_rt_api=>status_*` | ledger 16.2 |
| L15 | No released API to detect UTF-16 surrogates → cut chunks only after ASCII chars | ledger 18.0, TS §18.2 |
| L16 | `sstring(1333)` avoids the ATC "Table Attributes Check" finding raised by STRING fields | ledger 18.1 |
| L17 | Duration grows faster than element count (CUS 2026-12-01: 490 ≈ 31 s, 3,550 ≈ 295 s, 8,550 ≈ 1,497 s) — size `Timeout` accordingly | ledger Phase 3 |
| L18 | Engine deploys on a shared repository affect a running dispatcher immediately: ensure no `QUEUED`/`RUNNING` request whose storage format changes (D28 prerequisite) | TS §18.5 (18.0) |

## 6. Build/tooling notes (MCP `vsp`, recorded 2026-12-01..03)
- `deploy_from_file` on an existing class main source → HTTP 423 lock; use `edit CLAS` (full source) or `EDITSOURCE` steps. Test include: create via LOCK → `create CLAS_TEST_INCLUDE` → UNLOCK, then `EDITSOURCE` on `…/includes/testclasses`.
- Activation may report success while an object stays inactive / `partlyActive` → always check `/activation/inactiveobjects`; real errors via ADT checkruns.
- AUnit results were confirmed through ADT REST (MCP output did not show alerts).
- `pre-cud-guard` hook misread metadata `name` → pass `object_name` explicitly.
- Data-preview script skipped empty cells → avoid selecting columns that may be empty.

## 7. DEV vs CUS (dated facts)
- DEV client 080 = build; CUS client 100 = test with PS business data and `YY1_*` fields; one shared repository — code is active in both without transport (project.md, user 2026-12-01). Config rows (`ZAPI_FWK_CONFIG`) are per client.
- 2026-12-03: D28 complete — 18.0–18.4 built; 18.5 CUS tests (emoji / blank at the 1333 boundary) PASS; 18.6 dropped the 4 STRING fields (CUS: 13 rows kept, old payload data gone); 18.7 ATC: `ZTB_API_ASYNC` 0 findings, engine 0 errors / 0 warnings. Requests stored before 18.4 return empty `items` / empty `error.message` in GET status (accepted).
- 2026-12-03: D26 CUS test 17.3 (temporary `Timeout = 60`) still TODO — `cancel_job` behavior on a running job unconfirmed.
- AUnit 2026-12-03: engine 15 methods, `ZCL_IB_PS_STRUCT_LOAD` 22, `ZCL_IB_ASYNC_CHECK_STATUS` 3 — 0 alerts (ledger 18.4).
