--------------------------- MODULE AgentSupervision ---------------------------
(***************************************************************************
 * Formal TLA+ specification of HiveMind OS multi-agent supervision,
 * parent/child kill cascades, asynchronous event-listener status updates,
 * wait_for_agent lag handling, and UserInteractionGate unblocking.
 *
 * Rust source modeled:
 *   crates\hive-agents\src\supervisor.rs
 *     - spawn_agent()
 *     - kill_agent()
 *     - spawn_event_listener()
 *     - wait_for_agent()
 *   crates\hive-agents\src\runner.rs
 *     - AgentRunner::run()
 *   crates\hive-loop\src\legacy\interaction.rs
 *     - UserInteractionGate (create_request, respond, close)
 *
 * Parameterized by Mode:
 *   - "current"  : models the current Rust implementation:
 *                  (a) spawn_agent() checks `parent.status == Terminating`,
 *                      drops the DashMap ref, then inserts the child — racing
 *                      with kill_agent() and creating orphaned children;
 *                  (b) spawn_event_listener() blindly overwrites `handle.status`
 *                      from queued AgentStatusChanged events, reverting a
 *                      `Terminating` parent back to `Active`;
 *                  (c) wait_for_agent() relies on `handle.status` being updated
 *                      by the broadcast event listener — if the broadcast
 *                      channel lags and drops completion events, wait_for_agent
 *                      sees stale `Active` and hangs until timeout.
 *   - "hardened" : models the fixed protocol:
 *                  (a) atomic parent check + child insertion under a tree/
 *                      lifecycle lock and kill cascade draining children after
 *                      marking Terminating;
 *                  (b) event listener preserves monotonic Terminating status;
 *                  (c) AgentRunner writes terminal state to a direct watch/
 *                      atomic slot synchronously before broadcasting, so
 *                      wait_for_agent never hangs on broadcast lag.
 ***************************************************************************)

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Mode,           \* "current" or "hardened"
    MaxQueueLen     \* Broadcast buffer capacity before lag occurs (e.g. 2)

ASSUME Mode \in {"current", "hardened"}
ASSUME MaxQueueLen \in Nat /\ MaxQueueLen >= 1

Agents     == {"p", "c"}
Statuses   == {"None", "Spawning", "Waiting", "Active", "Terminating", "Done"}
RunnerPCs  == {"NotStarted", "Active", "BlockedOnGate", "Done"}

VARIABLES
    \* Supervisor DashMap state (`self.agents`)
    inMap,              \* Subset of Agents present in self.agents
    mapStatus,          \* [Agents -> Statuses] handle.status in DashMap
    directDone,         \* [Agents -> BOOLEAN] hardened direct completion flag (watch/atomic)
    parentOf,           \* [Agents -> Agents \cup {"None"}]

    \* Runner runtime state
    runnerState,        \* [Agents -> RunnerPCs]
    gatePending,        \* [Agents -> BOOLEAN] whether runner is awaiting a live oneshot
    gateClosed,         \* [Agents -> BOOLEAN] whether gate.close() was called
    cancelToken,        \* [Agents -> BOOLEAN] whether cancellation_token was cancelled

    \* Bounded broadcast channel (`event_tx`) consumed by spawn_event_listener
    listenerQueue,      \* Sequence of [agent |-> a, status |-> s]

    \* Concurrent supervisor operations
    spawnPc,            \* "Idle", "CheckedParent", "Done" (spawning child "c" under "p")
    killPc,             \* "Idle", "MarkedTerminating", "CollectedChildren", "Done" (killing "p")
    killTargets,        \* Snapshot of children collected by kill_agent("p")
    waiterState,        \* "Idle", "Waiting", "Returned" (wait_for_agent("p"))
    waiterLagged,       \* Whether waiter experienced RecvError::Lagged

    \* Audit latch for Terminating monotonicity
    terminatingReverted \* TRUE if mapStatus["p"] ever reverted from Terminating to Active/Waiting

vars == <<inMap, mapStatus, directDone, parentOf, runnerState, gatePending,
          gateClosed, cancelToken, listenerQueue, spawnPc, killPc,
          killTargets, waiterState, waiterLagged, terminatingReverted>>

-----------------------------------------------------------------------------
\* Helpers
-----------------------------------------------------------------------------

\* Append a status event to the bounded broadcast queue; if full, drop oldest
\* (modeling tokio::sync::broadcast ring-buffer overwrite / RecvError::Lagged).
EnqueueStatus(q, a, s) ==
    LET ev == [agent |-> a, status |-> s] IN
    IF Len(q) < MaxQueueLen THEN Append(q, ev)
    ELSE Append(Tail(q), ev)

-----------------------------------------------------------------------------
\* Initial state: parent agent "p" is spawned and active; child "c" not yet spawned.
-----------------------------------------------------------------------------

Init ==
    /\ inMap = {"p"}
    /\ mapStatus = [a \in Agents |-> IF a = "p" THEN "Spawning" ELSE "None"]
    /\ directDone = [a \in Agents |-> FALSE]
    /\ parentOf = [a \in Agents |-> "None"]
    /\ runnerState = [a \in Agents |-> IF a = "p" THEN "Active" ELSE "NotStarted"]
    /\ gatePending = [a \in Agents |-> FALSE]
    /\ gateClosed = [a \in Agents |-> FALSE]
    /\ cancelToken = [a \in Agents |-> FALSE]
    \* Runner "p" has already emitted AgentStatusChanged("p", "Active") into broadcast.
    /\ listenerQueue = <<[agent |-> "p", status |-> "Active"]>>
    /\ spawnPc = "Idle"
    /\ killPc = "Idle"
    /\ killTargets = {}
    /\ waiterState = "Idle"
    /\ waiterLagged = FALSE
    /\ terminatingReverted = FALSE

-----------------------------------------------------------------------------
\* Event listener task (supervisor.rs:spawn_event_listener)
-----------------------------------------------------------------------------

EventListenerConsume ==
    /\ Len(listenerQueue) > 0
    /\ LET ev == Head(listenerQueue)
           a  == ev.agent
           s  == ev.status
       IN
       /\ listenerQueue' = Tail(listenerQueue)
       /\ IF a \in inMap THEN
              IF Mode = "hardened" /\ mapStatus[a] = "Terminating" /\ s # "Done" THEN
                  \* Hardened: never overwrite Terminating with non-terminal status.
                  /\ UNCHANGED <<mapStatus, terminatingReverted>>
              ELSE
                  /\ mapStatus' = [mapStatus EXCEPT ![a] = s]
                  /\ terminatingReverted' =
                        (terminatingReverted \/ (mapStatus[a] = "Terminating" /\ s \in {"Active", "Waiting"}))
          ELSE
              UNCHANGED <<mapStatus, terminatingReverted>>
    /\ UNCHANGED <<inMap, directDone, parentOf, runnerState, gatePending,
                   gateClosed, cancelToken, spawnPc, killPc, killTargets,
                   waiterState, waiterLagged>>

\* Model broadcast lag: listener skips an event because of high event traffic
\* (e.g. TokenDelta bursts filling the broadcast buffer).
EventListenerLagDrop ==
    /\ Len(listenerQueue) > 0
    /\ listenerQueue' = Tail(listenerQueue)
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, runnerState,
                   gatePending, gateClosed, cancelToken, spawnPc, killPc,
                   killTargets, waiterState, waiterLagged, terminatingReverted>>

-----------------------------------------------------------------------------
\* Runner actions & UserInteractionGate
-----------------------------------------------------------------------------

\* Parent runner blocks on UserInteractionGate (e.g. ask_user / tool approval).
RunnerBlockOnGate(a) ==
    /\ a \in inMap
    /\ runnerState[a] = "Active"
    /\ ~cancelToken[a]
    /\ ~gateClosed[a]
    /\ runnerState' = [runnerState EXCEPT ![a] = "BlockedOnGate"]
    /\ gatePending' = [gatePending EXCEPT ![a] = TRUE]
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, gateClosed,
                   cancelToken, listenerQueue, spawnPc, killPc, killTargets,
                   waiterState, waiterLagged, terminatingReverted>>

\* User responds to pending gate, unblocking the runner.
UserRespondGate(a) ==
    /\ runnerState[a] = "BlockedOnGate"
    /\ gatePending[a]
    /\ ~gateClosed[a]
    /\ gatePending' = [gatePending EXCEPT ![a] = FALSE]
    /\ runnerState' = [runnerState EXCEPT ![a] = "Active"]
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, gateClosed,
                   cancelToken, listenerQueue, spawnPc, killPc, killTargets,
                   waiterState, waiterLagged, terminatingReverted>>

\* Runner blocked on gate unblocks via RecvError when gate is closed / cancelled.
RunnerUnblockOnKill(a) ==
    /\ runnerState[a] = "BlockedOnGate"
    /\ (gateClosed[a] \/ cancelToken[a])
    /\ gatePending' = [gatePending EXCEPT ![a] = FALSE]
    /\ runnerState' = [runnerState EXCEPT ![a] = "Done"]
    /\ directDone'  = [directDone  EXCEPT ![a] = TRUE]
    /\ listenerQueue' = EnqueueStatus(listenerQueue, a, "Done")
    /\ UNCHANGED <<inMap, mapStatus, parentOf, gateClosed, cancelToken,
                   spawnPc, killPc, killTargets, waiterState, waiterLagged,
                   terminatingReverted>>

\* Active runner finishes normally (or observes cancellation_token).
RunnerFinish(a) ==
    /\ runnerState[a] = "Active"
    /\ runnerState' = [runnerState EXCEPT ![a] = "Done"]
    /\ directDone'  = [directDone  EXCEPT ![a] = TRUE]
    /\ listenerQueue' = EnqueueStatus(listenerQueue, a, "Done")
    /\ UNCHANGED <<inMap, mapStatus, parentOf, gatePending, gateClosed,
                   cancelToken, spawnPc, killPc, killTargets, waiterState,
                   waiterLagged, terminatingReverted>>

-----------------------------------------------------------------------------
\* Spawning child "c" under parent "p" (supervisor.rs:spawn_agent)
-----------------------------------------------------------------------------

\* Step 1 (current mode only): check parent status outside insertion critical section.
CurrentSpawnCheckParent ==
    /\ Mode = "current"
    /\ spawnPc = "Idle"
    /\ "p" \in inMap
    /\ mapStatus["p"] # "Terminating"
    /\ spawnPc' = "CheckedParent"
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, runnerState,
                   gatePending, gateClosed, cancelToken, listenerQueue,
                   killPc, killTargets, waiterState, waiterLagged,
                   terminatingReverted>>

\* Step 2 (current mode): insert child "c" into DashMap without re-checking parent!
CurrentSpawnInsertChild ==
    /\ Mode = "current"
    /\ spawnPc = "CheckedParent"
    /\ "c" \notin inMap
    /\ inMap'       = inMap \cup {"c"}
    /\ mapStatus'   = [mapStatus   EXCEPT !["c"] = "Active"]
    /\ parentOf'    = [parentOf    EXCEPT !["c"] = "p"]
    /\ runnerState' = [runnerState EXCEPT !["c"] = "Active"]
    /\ spawnPc'     = "Done"
    /\ UNCHANGED <<directDone, gatePending, gateClosed, cancelToken,
                   listenerQueue, killPc, killTargets, waiterState,
                   waiterLagged, terminatingReverted>>

\* Hardened atomic spawn: parent existence, non-Terminating check, and child
\* insertion execute atomically under the lifecycle guard.
HardenedSpawnChild ==
    /\ Mode = "hardened"
    /\ spawnPc = "Idle"
    /\ "p" \in inMap
    /\ "c" \notin inMap
    /\ mapStatus["p"] # "Terminating"
    /\ killPc = "Idle"
    /\ inMap'       = inMap \cup {"c"}
    /\ mapStatus'   = [mapStatus   EXCEPT !["c"] = "Active"]
    /\ parentOf'    = [parentOf    EXCEPT !["c"] = "p"]
    /\ runnerState' = [runnerState EXCEPT !["c"] = "Active"]
    /\ spawnPc'     = "Done"
    /\ UNCHANGED <<directDone, gatePending, gateClosed, cancelToken,
                   listenerQueue, killPc, killTargets, waiterState,
                   waiterLagged, terminatingReverted>>

-----------------------------------------------------------------------------
\* Killing parent "p" and its descendants (supervisor.rs:kill_agent)
-----------------------------------------------------------------------------

KillMarkTerminating ==
    /\ killPc = "Idle"
    /\ "p" \in inMap
    /\ mapStatus' = [a \in Agents |->
            IF a \in inMap /\ (a = "p" \/ parentOf[a] = "p")
            THEN "Terminating"
            ELSE mapStatus[a]]
    /\ killPc' = "MarkedTerminating"
    /\ UNCHANGED <<inMap, directDone, parentOf, runnerState, gatePending,
                   gateClosed, cancelToken, listenerQueue, spawnPc,
                   killTargets, waiterState, waiterLagged, terminatingReverted>>

KillCollectChildren ==
    /\ killPc = "MarkedTerminating"
    /\ killTargets' = {a \in inMap : parentOf[a] = "p"}
    /\ killPc' = "CollectedChildren"
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, runnerState,
                   gatePending, gateClosed, cancelToken, listenerQueue,
                   spawnPc, waiterState, waiterLagged, terminatingReverted>>

KillFinishSubtree ==
    /\ killPc = "CollectedChildren"
    /\ LET targets ==
            IF Mode = "hardened"
            THEN {a \in inMap : a = "p" \/ parentOf[a] = "p"}
            ELSE (killTargets \cup {"p"}) \cap inMap
       IN
       /\ cancelToken' = [a \in Agents |-> IF a \in targets THEN TRUE ELSE cancelToken[a]]
       /\ gateClosed'  = [a \in Agents |-> IF a \in targets THEN TRUE ELSE gateClosed[a]]
       /\ inMap'       = inMap \ targets
       /\ mapStatus'   = [a \in Agents |-> IF a \in targets THEN "None" ELSE mapStatus[a]]
       /\ killPc'      = "Done"
    /\ UNCHANGED <<directDone, parentOf, runnerState, gatePending,
                   listenerQueue, spawnPc, killTargets, waiterState,
                   waiterLagged, terminatingReverted>>

-----------------------------------------------------------------------------
\* wait_for_agent("p") (supervisor.rs:949-1007)
-----------------------------------------------------------------------------

WaiterStart ==
    /\ waiterState = "Idle"
    /\ "p" \in inMap
    /\ IF mapStatus["p"] = "Done" \/ (Mode = "hardened" /\ directDone["p"]) THEN
           waiterState' = "Returned"
       ELSE
           waiterState' = "Waiting"
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, runnerState,
                   gatePending, gateClosed, cancelToken, listenerQueue,
                   spawnPc, killPc, killTargets, waiterLagged,
                   terminatingReverted>>

\* Waiter observes completion either via broadcast event (no lag) or via
\* direct status check after lag / kill.
WaiterObserveDone ==
    /\ waiterState = "Waiting"
    /\ IF Mode = "hardened" THEN
           \* Hardened: checks synchronous directDone flag (or agent removed).
           /\ (directDone["p"] \/ "p" \notin inMap)
           /\ waiterState' = "Returned"
           /\ UNCHANGED waiterLagged
       ELSE
           \* Current: checks mapStatus["p"] == "Done" (updated only by event listener!).
           \* If listener lagged and missed Done, mapStatus["p"] stays "Active"
           \* even though runnerState["p"] = "Done"!
           /\ mapStatus["p"] = "Done"
           /\ waiterState' = "Returned"
           /\ UNCHANGED waiterLagged
    /\ UNCHANGED <<inMap, mapStatus, directDone, parentOf, runnerState,
                   gatePending, gateClosed, cancelToken, listenerQueue,
                   spawnPc, killPc, killTargets, terminatingReverted>>

-----------------------------------------------------------------------------
\* Next-state relation & Fairness
-----------------------------------------------------------------------------

Next ==
    \/ EventListenerConsume
    \/ EventListenerLagDrop
    \/ \E a \in Agents : RunnerBlockOnGate(a)
    \/ \E a \in Agents : UserRespondGate(a)
    \/ \E a \in Agents : RunnerUnblockOnKill(a)
    \/ \E a \in Agents : RunnerFinish(a)
    \/ CurrentSpawnCheckParent
    \/ CurrentSpawnInsertChild
    \/ HardenedSpawnChild
    \/ KillMarkTerminating
    \/ KillCollectChildren
    \/ KillFinishSubtree
    \/ WaiterStart
    \/ WaiterObserveDone

\* Weak fairness on progress actions (not on optional spawns/kills/lag drops).
Fairness ==
    /\ WF_vars(KillCollectChildren)
    /\ WF_vars(KillFinishSubtree)
    /\ \A a \in Agents : WF_vars(RunnerUnblockOnKill(a))
    /\ \A a \in Agents : WF_vars(RunnerFinish(a))
    /\ WF_vars(WaiterObserveDone)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Safety Invariants & Liveness Properties
-----------------------------------------------------------------------------

TypeOK ==
    /\ inMap \subseteq Agents
    /\ mapStatus \in [Agents -> Statuses]
    /\ directDone \in [Agents -> BOOLEAN]
    /\ parentOf \in [Agents -> Agents \cup {"None"}]
    /\ runnerState \in [Agents -> RunnerPCs]
    /\ gatePending \in [Agents -> BOOLEAN]
    /\ gateClosed \in [Agents -> BOOLEAN]
    /\ cancelToken \in [Agents -> BOOLEAN]
    /\ Len(listenerQueue) <= MaxQueueLen
    /\ spawnPc \in {"Idle", "CheckedParent", "Done"}
    /\ killPc \in {"Idle", "MarkedTerminating", "CollectedChildren", "Done"}
    /\ killTargets \subseteq Agents
    /\ waiterState \in {"Idle", "Waiting", "Returned"}
    /\ waiterLagged \in BOOLEAN
    /\ terminatingReverted \in BOOLEAN

\* INV-1: No orphaned agents — every agent present in self.agents with a parent
\* must have its parent still present in self.agents.
NoOrphanedAgents ==
    \A a \in inMap : parentOf[a] # "None" => parentOf[a] \in inMap

\* INV-2: Once kill_agent marks an agent Terminating, async event-listener
\* messages must never revert its status back to Active or Waiting.
TerminatingIsSticky ==
    ~terminatingReverted

\* LIVENESS-1: Once parent runner reaches Done, any active wait_for_agent("p")
\* eventually returns (never hangs forever even if broadcast lagged).
WaiterEventuallyReturns ==
    (waiterState = "Waiting" /\ runnerState["p"] = "Done") ~> (waiterState = "Returned")

\* LIVENESS-2: Once kill_agent finishes on an agent, its runner unblocks and
\* releases any pending UserInteractionGate.
KilledRunnerEventuallyExits ==
    \A a \in Agents : (cancelToken[a] /\ gateClosed[a]) ~> (runnerState[a] = "Done" /\ ~gatePending[a])

=============================================================================
