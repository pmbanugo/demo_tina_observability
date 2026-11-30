# Departure Board Demo — Video Prep Notes

A zero-lock, zero-runtime-allocation, zero-`printf` showcase of **Runtime Recording**, **Supervision**, and **Health Monitoring** in ~255 lines across 3 small files: a `Station`  Isolate (aka actor) dispatches `TRAIN_COUNT` trains across `LINE_COUNT` supervised train `Line` Isolates running on a set number of Shards (configured via `SHARD_COUNT`), while a dedicated background **Output Engine** thread formats and streams structured framework and application records (`stderr` by default).

> This code is runnable only with the non-OSS licensed version of Tina, not the currently open-sourced version. It’s intended for demo purpose, specifically those who listened to this specific [YouTube video](https://www.youtube.com/watch?v=zkh_0ZeQPkA)

## Why Runtime Recording + Health Monitor Is Exciting

1. **Zero `printf` / Zero Hot-Path Logging Cost:**
   - Conventional logging (`logger.info(...)` on worker threads) mix up business logic with string formatting, locks, heap allocation, clock syscalls, and blocking I/O. That’s why turning on diagnostics on a production system under load slows down or changes/hides the bug.
   - Here, there is **not a single `fmt.print*` call anywhere in the program**. `Line` and `Station` event handlers are `proc "contextless"`: they emit static typed data (`Train_Boarded`, `Train_Departed`, `Line_Faulted`, `Station_Summary`) into dedicated container/storage, while Tina's dedicated **Output Engine** thread formats and renders enums and fields (e.g `reason=.Signal_Failure`) off the Shard threads.
2. **Self-Healing Supervision (`One_For_One`):**
   - When `Line 0` hits a signal failure (`tina.fault(turn, Line_Fault.Signal_Failure)`), Shard 0's supervisor replaces it in ~100 microseconds (`#id:1 -> #id:2 -> #id:3`, `outcome=.Recovered`) within `RESTART_COUNT_MAX` while `Line 1` on Shard 1 keeps running untouched, and `Station` re-dispatches the interrupted train until all `TRAIN_COUNT` trains depart.
3. **Honest Failure via the Dedicated Health Monitor (`exit 71`):** Tina's independent **Health Monitor** thread watches the progress of other subsystems and supervision budgets: when crashes exceed `RESTART_COUNT_MAX`, it refuses to limp along as a zombie and immediately exits with code **`71`**, so tools like `systemd`, `launchd`, or Kubernetes can restart or fail over cleanly.

## Commands To Run On Camera

```sh
# 1. Clean fault-free run (FAULT_COUNT=0, TRAIN_COUNT=6):
#    18 lines total on stderr: boot -> 6 Train_Departed -> Station_Summary -> graceful Shutdown drain
odin run notes/demos/departure_board

# 2. Detailed profile: compile-enables verbose Train_Boarded records alongside Train_Departed
odin run notes/demos/departure_board -define:TINA_RUNTIME_RECORDING_PROFILE=Detailed

# 3. Recoverable faults (FAULT_COUNT=2 within RESTART_COUNT_MAX=3) — 7 curated story lines:
#    Watch Line 0 fault twice (#id:1 -> #id:2, reason=.Signal_Failure), recover in ~100us, and depart Train 1 on #id:3!
odin run notes/demos/departure_board -define:FAULT_COUNT=2 2>&1 | \
  grep --color=always -E 'Line_Faulted|outcome=\.[A-Za-z]+|#id:[0-9]+.*train_number=1\}|Station_Summary|Active->Shutdown_Requested'

# 4. Multi-Shard scaling (4 Shards, 8 Lines, 24 trains):
odin run notes/demos/departure_board -define:SHARD_COUNT=4 -define:LINE_COUNT=8 -define:TRAIN_COUNT=24

# 5. Exceeding the restart budget (FAULT_COUNT=2 with RESTART_COUNT_MAX=1):
#    Supervision exhausts -> Health Monitor terminates immediately with exit=71
odin run notes/demos/departure_board -define:FAULT_COUNT=2 -define:RESTART_COUNT_MAX=1 2>/dev/null; echo "exit=$?"

# 6. Complete compile-time erasure (Disabled):
#    0 bytes of output, 0 journal bytes allocated, @(disabled=...) erases record calls — exits 0
odin run notes/demos/departure_board -define:TINA_RUNTIME_RECORDING_PROFILE=Disabled; echo "exit=$?"
```

## File Map (Reading Order)

| File | Role |
|---|---|
| `line.odin` | Worker actor (~83 lines, zero `when` blocks): receives `Train_Dispatch` directly, emits typed `Line_Record` structs (`Train_Boarded` verbose, `Train_Departed`, `Line_Faulted` with `reason = .Signal_Failure`), announces its fresh `Endpoint` on startup/restart, and returns `tina.fault` on signal failure. |
| `station.odin` | Coordinator actor (~82 lines, zero `when` blocks): tracks each Line's latest `Endpoint` and active train number, re-dispatches interrupted trains after a supervised restart, emits `Station_Summary`, and requests clean Shutdown. |
| `main.odin` | Entry point (~90 lines): `#config` knobs, `One_For_One` supervision per Shard, single up-front memory preparation, background Output Engine binding, and final `Shutdown` check. |

## "Why Is That There?" — Viewer Q&A

1. **Why does a restarted `Line` send `tina.self_endpoint(turn)` in `Line_Opened`?**
   Every `Endpoint` carries a unique incarnation number (`#id:1 -> #id:2 -> #id:3`). Sending `self_endpoint(turn)` in `start_line` hands `Station` the replacement's new address, while any stale address for the crashed instance is automatically rejected.
3. **Why is there no retry queue or backpressure loop around `tina.send`?**
   Each `Line` Isolate follows a strict 1-in-flight request/response rhythm (`Line_Opened` / `Train_Departed` -> `Train_Dispatch`), so at most one message per Line is in flight in either direction.
4. **Why are framework and application records in separate `ess` and `app` streams?**
   Each thread reserves separate ring buffers for `ess` (Essential framework events like supervision recovery and shutdown) and `app` (application events), so noisy domain events can never overwrite crash or supervision diagnostics.
5. **Why does graceful Shutdown always flush `Station_Summary`, while `exit=71` exits immediately?**
   On clean Shutdown, the Health Monitor waits for all Shards to finish and lets the Output Engine flush every remaining record before closing. On unrecoverable supervision failure (`exit=71`), the Health Monitor exits immediately so a stuck `stderr` pipe can never block the OS supervisor from restarting the process.
# demo_tina_observability
