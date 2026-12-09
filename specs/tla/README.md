# HiveMind OS TLA+ Specifications

Formal TLA+ models for the four concurrency-, crash-recovery-, and security-critical protocols in HiveMind OS.

Each `.tla` module is parameterized by `Mode \in {"hardened", "current"}` and paired with two TLC model configurations:

- `<Spec>.cfg` (`Mode = "hardened"`): verifies that the hardened protocol (implemented in the Rust crates) satisfies all safety invariants and temporal liveness properties with 0 errors.
- `<Spec>_current.cfg` (`Mode = "current"`): models the pre-hardening baseline behavior to reproduce the original counterexample traces for regression reference.

## Specifications

| Spec | Rust code modeled | Verified properties (`hardened`) | Counterexamples found (`current`) |
| --- | --- | --- | --- |
| [`WorkflowLifecycle.tla`](WorkflowLifecycle.tla) | `crates\hive-workflow\src\executor.rs` (`run_loop`, `pause`, `resume`, `kill`, `respond_to_gate`, `recover_instances`, `instance_locks`) | `AtMostOneRunLoop`, `NoExecutionWhenPausedOrTerminal`, `TerminalStatesAbsorbing` | (1) `run_loop` drops `instance_id` from `instance_locks` while holding `_guard`, breaking mutual exclusion across lock generations; (2) spawned `run_loop` tasks re-acquire the lock without checking `instance.status == Running`, executing steps after `pause()`/`kill()` already cleared their flags. |
| [`TriggerDeduplication.tla`](TriggerDeduplication.tla) | `crates\hive-workflow-service\src\triggers.rs` (`start`, `replay_missed_events`, `evaluate_event`, `tick_cron`) | `AtMostOnceLaunch`, `NoOrphanDedupEntry`, `AllEventsEventuallyLaunched`, `AllCronsEventuallyLaunched` | (1) Pre-launch `mark_trigger_seen` commits separately before instance creation, so a crash in between permanently suppresses the trigger; (2) `tick_cron` launches before persisting `set_cron_last_run`, allowing double-launch on crash; (3) `replay_missed_events` runs before live `EventBus` subscription. |
| [`DataClassificationGate.tla`](DataClassificationGate.tla) | `crates\hive-loop\src\classification_middleware.rs`, `crates\hive-loop\src\legacy\tool_execution.rs`, `crates\hive-loop\src\legacy\tool_handlers.rs`, `crates\hive-agents\src\runner.rs` | `EffectiveTracksTaint`, `NoUnapprovedExfiltration` | (1) Child agent results return hardcoded `DataClass::Internal` and bypass `DataClassificationMiddleware::after_tool_result` (which only checks `FILE_READ_TOOLS`), letting child-read `Restricted` data enter the parent without escalating `effective_data_class`; (2) parallel outbound tools do not re-check `effective_data_class` after awaiting `UserInteractionGate` approval. |
| [`AgentSupervision.tla`](AgentSupervision.tla) | `crates\hive-agents\src\supervisor.rs`, `crates\hive-agents\src\runner.rs`, `crates\hive-loop\src\legacy\interaction.rs` | `NoOrphanedAgents`, `TerminatingIsSticky`, `WaiterEventuallyReturns`, `KilledRunnerEventuallyExits` | (1) `spawn_event_listener` can overwrite `Terminating` back to `Active` from queued status events; (2) TOCTOU between checking parent `Terminating` in `spawn_agent` and inserting the child can leave an orphaned child after `kill_agent`; (3) broadcast lag dropping `AgentStatusChanged(Done)` leaves `wait_for_agent` seeing stale `Active`. |

## Running TLC

Requires Java 11+ and `tla2tools.jar` (from [tlaplus/tlaplus releases](https://github.com/tlaplus/tlaplus/releases)).

```powershell
# Verify all 4 hardened specs (exits 0 when all pass)
.\specs\tla\run-tlc.ps1

# Auto-download tla2tools.jar into %LOCALAPPDATA%\tla-tools\ if not installed
.\specs\tla\run-tlc.ps1 -DownloadJar

# Reproduce current-implementation counterexample for one spec
.\specs\tla\run-tlc.ps1 -Spec WorkflowLifecycle -Mode current
```
