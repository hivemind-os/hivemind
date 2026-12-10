--------------------------- MODULE WorkflowLifecycle ---------------------------
(***************************************************************************
 * Formal TLA+ specification of HiveMind OS WorkflowEngine instance
 * lifecycle, locking, pause/resume/kill races, and crash recovery.
 *
 * Rust source modeled:
 *   crates\hive-workflow\src\executor.rs
 *     - instance_lock() / instance_locks map removal
 *     - launch_with_id() / launch_background()
 *     - run_loop()
 *     - pause() / resume() / kill()
 *     - respond_to_gate()
 *     - recover_instances()
 *
 * Parameterized by Mode:
 *   - "current"  : models the current Rust implementation verbatim,
 *                  including (a) removing instance_id from `instance_locks`
 *                  while still holding the mutex guard, and (b) dropping the
 *                  instance lock before spawning `run_loop` without checking
 *                  `instance.status == Running` on entry.
 *   - "hardened" : models the fixed protocol: stable per-instance lock
 *                  (never evicted while held/referenced) and authoritative
 *                  `dbStatus == "Running"` guard inside `run_loop`.
 ***************************************************************************)

EXTENDS Naturals, FiniteSets

CONSTANTS
    Mode,           \* "current" or "hardened"
    Workers,        \* Set of concurrent async tasks (e.g. {"w1", "w2"})
    MaxLockGens     \* Upper bound on lock generation IDs (e.g. 3)

ASSUME Mode \in {"current", "hardened"}
ASSUME MaxLockGens \in Nat /\ MaxLockGens >= 1

TerminalStatuses == {"Completed", "Failed", "Killed"}
AllStatuses      == {"Running", "WaitingOnInput", "Paused"} \cup TerminalStatuses
StepStatuses     == {"Pending", "WaitingOnInput", "Completed"}
LockIds          == 1..MaxLockGens

VARIABLES
    dbStatus,               \* Persisted SQLite WorkflowInstance.status
    stepStatus,             \* Persisted StepState.status for a gate-capable step
    lockMap,                \* Current lock generation ID in `instance_locks` (0 = absent)
    nextLockGen,            \* Next lock generation ID to allocate if absent from lockMap
    lockHolder,             \* [LockIds -> Workers \cup {"None"}] mutex ownership per Arc<Mutex>
    pausedFlag,             \* Whether instance_id is in `self.paused`
    killedFlag,             \* Whether instance_id is in `self.killed`
    workerOp,               \* [Workers -> {"None","RunLoop","Pause","Resume","Kill","RespondGate","Recover"}]
    workerPc,               \* [Workers -> phase string]
    workerLock,             \* [Workers -> 0..MaxLockGens] lock generation captured by worker
    activeLoops,            \* Subset of Workers currently executing inside run_loop
    terminalObserved,       \* "None" or the first terminal dbStatus ever persisted
    executedWhileInactive   \* TRUE if a worker executed a step when dbStatus # "Running"

vars == <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
          pausedFlag, killedFlag, workerOp, workerPc, workerLock,
          activeLoops, terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* Helper predicates
-----------------------------------------------------------------------------

IsTerminal(s) == s \in TerminalStatuses

RecordTerminal(s) ==
    IF terminalObserved = "None" /\ IsTerminal(s)
    THEN s
    ELSE terminalObserved

\* Obtain lock generation ID from lockMap, allocating a new one if absent
\* (models WorkflowEngine::instance_lock).
AcquireMapEntry(w, nextPc) ==
    IF lockMap # 0 THEN
        /\ workerLock' = [workerLock EXCEPT ![w] = lockMap]
        /\ workerPc'   = [workerPc   EXCEPT ![w] = nextPc]
        /\ UNCHANGED <<lockMap, nextLockGen>>
    ELSE
        /\ nextLockGen <= MaxLockGens
        /\ lockMap'     = nextLockGen
        /\ nextLockGen' = nextLockGen + 1
        /\ workerLock'  = [workerLock EXCEPT ![w] = nextLockGen]
        /\ workerPc'    = [workerPc   EXCEPT ![w] = nextPc]

\* Acquire the TokioMutex referenced by workerLock[w].
AcquireMutex(w, nextPc) ==
    LET lid == workerLock[w] IN
    /\ lid \in LockIds
    /\ lockHolder[lid] = "None"
    /\ lockHolder' = [lockHolder EXCEPT ![lid] = w]
    /\ workerPc'   = [workerPc   EXCEPT ![w] = nextPc]

\* Release the TokioMutex held by worker w.
ReleaseMutex(w) ==
    LET lid == workerLock[w] IN
    /\ lid \in LockIds
    /\ lockHolder[lid] = w
    /\ lockHolder' = [lockHolder EXCEPT ![lid] = "None"]
    /\ workerLock' = [workerLock EXCEPT ![w] = 0]

-----------------------------------------------------------------------------
\* Initial state: a freshly created Running instance with a pending worker
\* spawned to execute run_loop (models setup_instance + launch_background).
-----------------------------------------------------------------------------

Init ==
    /\ dbStatus = "Running"
    /\ stepStatus = "Pending"
    /\ lockMap = 1
    /\ nextLockGen = 2
    /\ lockHolder = [l \in LockIds |-> "None"]
    /\ pausedFlag = FALSE
    /\ killedFlag = FALSE
    /\ workerOp = [w \in Workers |-> IF w = CHOOSE x \in Workers : TRUE THEN "RunLoop" ELSE "None"]
    /\ workerPc = [w \in Workers |-> IF w = CHOOSE x \in Workers : TRUE THEN "GetLock" ELSE "Idle"]
    /\ workerLock = [w \in Workers |-> 0]
    /\ activeLoops = {}
    /\ terminalObserved = "None"
    /\ executedWhileInactive = FALSE

-----------------------------------------------------------------------------
\* Starting operations on an Idle worker
-----------------------------------------------------------------------------

StartPause(w) ==
    /\ workerPc[w] = "Idle"
    /\ ~IsTerminal(dbStatus)
    /\ workerOp'   = [workerOp EXCEPT ![w] = "Pause"]
    /\ workerPc'   = [workerPc EXCEPT ![w] = "GetLock"]
    /\ pausedFlag' = TRUE  \* pause() inserts into self.paused BEFORE acquiring lock
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
                   killedFlag, workerLock, activeLoops, terminalObserved,
                   executedWhileInactive>>

StartKill(w) ==
    /\ workerPc[w] = "Idle"
    /\ ~IsTerminal(dbStatus)
    /\ workerOp'   = [workerOp EXCEPT ![w] = "Kill"]
    /\ workerPc'   = [workerPc EXCEPT ![w] = "GetLock"]
    /\ killedFlag' = TRUE  \* kill() calls mark_killed() BEFORE acquiring lock
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
                   pausedFlag, workerLock, activeLoops, terminalObserved,
                   executedWhileInactive>>

StartResume(w) ==
    /\ workerPc[w] = "Idle"
    /\ dbStatus = "Paused"
    /\ workerOp' = [workerOp EXCEPT ![w] = "Resume"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "GetLock"]
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
                   pausedFlag, killedFlag, workerLock, activeLoops,
                   terminalObserved, executedWhileInactive>>

StartRespondGate(w) ==
    /\ workerPc[w] = "Idle"
    /\ dbStatus = "WaitingOnInput"
    /\ stepStatus = "WaitingOnInput"
    /\ workerOp' = [workerOp EXCEPT ![w] = "RespondGate"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "GetLock"]
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
                   pausedFlag, killedFlag, workerLock, activeLoops,
                   terminalObserved, executedWhileInactive>>

StartRecover(w) ==
    /\ workerPc[w] = "Idle"
    /\ dbStatus = "Running"
    \* Models recover_instances() probing try_lock() then spawning a RunLoop task.
    /\ workerOp' = [workerOp EXCEPT ![w] = "Recover"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "GetLock"]
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, lockHolder,
                   pausedFlag, killedFlag, workerLock, activeLoops,
                   terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* Common lock acquisition steps
-----------------------------------------------------------------------------

OpGetLock(w) ==
    /\ workerPc[w] = "GetLock"
    /\ AcquireMapEntry(w, "WaitMutex")
    /\ UNCHANGED <<dbStatus, stepStatus, lockHolder, pausedFlag, killedFlag,
                   workerOp, activeLoops, terminalObserved, executedWhileInactive>>

OpAcquireMutex(w) ==
    /\ workerPc[w] = "WaitMutex"
    /\ IF workerOp[w] = "RunLoop" THEN
           /\ AcquireMutex(w, "EnterLoop")
           /\ activeLoops' = activeLoops \cup {w}
       ELSE
           /\ AcquireMutex(w, "Critical")
           /\ UNCHANGED activeLoops
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, pausedFlag,
                   killedFlag, workerOp, workerLock, terminalObserved,
                   executedWhileInactive>>

-----------------------------------------------------------------------------
\* Pause critical section (executor.rs:773-812)
-----------------------------------------------------------------------------

PauseCritical(w) ==
    /\ workerOp[w] = "Pause"
    /\ workerPc[w] = "Critical"
    /\ ReleaseMutex(w)
    /\ pausedFlag' = FALSE  \* pause() clears self.paused before returning
    /\ IF IsTerminal(dbStatus) THEN
           UNCHANGED <<dbStatus, terminalObserved>>
       ELSE
           /\ dbStatus' = "Paused"
           /\ terminalObserved' = RecordTerminal("Paused")
    /\ workerOp' = [workerOp EXCEPT ![w] = "None"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<stepStatus, lockMap, nextLockGen, killedFlag, activeLoops,
                   executedWhileInactive>>

-----------------------------------------------------------------------------
\* Kill critical section (executor.rs:821-862)
-----------------------------------------------------------------------------

KillCritical(w) ==
    /\ workerOp[w] = "Kill"
    /\ workerPc[w] = "Critical"
    /\ ReleaseMutex(w)
    /\ killedFlag' = FALSE  \* kill() clears self.killed before returning
    /\ IF IsTerminal(dbStatus) THEN
           UNCHANGED <<dbStatus, terminalObserved>>
       ELSE
           /\ dbStatus' = "Killed"
           /\ terminalObserved' = RecordTerminal("Killed")
    /\ workerOp' = [workerOp EXCEPT ![w] = "None"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<stepStatus, lockMap, nextLockGen, pausedFlag, activeLoops,
                   executedWhileInactive>>

-----------------------------------------------------------------------------
\* Resume critical section (executor.rs:708-770)
\* Persists Running, drops lock, spawns background RunLoop (modeled by
\* transitioning this worker to SpawnedRunLoop -> GetLock).
-----------------------------------------------------------------------------

ResumeCritical(w) ==
    /\ workerOp[w] = "Resume"
    /\ workerPc[w] = "Critical"
    /\ ReleaseMutex(w)
    /\ pausedFlag' = FALSE
    /\ IF dbStatus = "Paused" THEN
           /\ dbStatus' = "Running"
           /\ workerOp' = [workerOp EXCEPT ![w] = "RunLoop"]
           /\ workerPc' = [workerPc EXCEPT ![w] = "GetLock"]
       ELSE
           /\ UNCHANGED dbStatus
           /\ workerOp' = [workerOp EXCEPT ![w] = "None"]
           /\ workerPc' = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<stepStatus, lockMap, nextLockGen, killedFlag, activeLoops,
                   terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* RespondGate critical section (executor.rs:864-1105)
\* Marks gate step Completed, sets dbStatus Running, drops lock, spawns RunLoop.
-----------------------------------------------------------------------------

RespondGateCritical(w) ==
    /\ workerOp[w] = "RespondGate"
    /\ workerPc[w] = "Critical"
    /\ ReleaseMutex(w)
    /\ IF ~IsTerminal(dbStatus) /\ stepStatus = "WaitingOnInput" THEN
           /\ stepStatus' = "Completed"
           /\ dbStatus'   = IF dbStatus = "WaitingOnInput" THEN "Running" ELSE dbStatus
           /\ workerOp'   = [workerOp EXCEPT ![w] = "RunLoop"]
           /\ workerPc'   = [workerPc EXCEPT ![w] = "GetLock"]
       ELSE
           /\ UNCHANGED <<stepStatus, dbStatus>>
           /\ workerOp'   = [workerOp EXCEPT ![w] = "None"]
           /\ workerPc'   = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<lockMap, nextLockGen, pausedFlag, killedFlag, activeLoops,
                   terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* Recover critical section (executor.rs:2208-2290)
\* Probes lock (here acquired then dropped before spawning RunLoop).
-----------------------------------------------------------------------------

RecoverCritical(w) ==
    /\ workerOp[w] = "Recover"
    /\ workerPc[w] = "Critical"
    /\ ReleaseMutex(w)
    /\ IF dbStatus = "Running" THEN
           /\ workerOp' = [workerOp EXCEPT ![w] = "RunLoop"]
           /\ workerPc' = [workerPc EXCEPT ![w] = "GetLock"]
       ELSE
           /\ workerOp' = [workerOp EXCEPT ![w] = "None"]
           /\ workerPc' = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, pausedFlag,
                   killedFlag, activeLoops, terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* RunLoop execution (executor.rs:1320-1545)
-----------------------------------------------------------------------------

\* Entry check inside run_loop:
\*   - In "current" mode, run_loop checks killedFlag and pausedFlag,
\*     NOT dbStatus (so if pause()/kill() already ran and cleared its flag
\*     while this spawned task was waiting for the lock, run_loop proceeds!).
\*   - In "hardened" mode, run_loop checks dbStatus = "Running" authoritatively.
RunLoopEnter(w) ==
    /\ workerOp[w] = "RunLoop"
    /\ workerPc[w] = "EnterLoop"
    /\ IF killedFlag THEN
           /\ killedFlag' = FALSE
           /\ workerPc' = [workerPc EXCEPT ![w] = IF Mode = "current" THEN "CleanupLock" ELSE "ExitRelease"]
           /\ UNCHANGED <<dbStatus, executedWhileInactive>>
       ELSE IF pausedFlag THEN
           /\ dbStatus' = IF IsTerminal(dbStatus) THEN dbStatus ELSE "Paused"
           /\ workerPc' = [workerPc EXCEPT ![w] = "ExitRelease"]
           /\ UNCHANGED <<killedFlag, executedWhileInactive>>
       ELSE IF Mode = "hardened" /\ dbStatus # "Running" THEN
           \* Hardened guard: never execute steps if DB status is Paused/Waiting/Terminal.
           /\ workerPc' = [workerPc EXCEPT ![w] = "ExitRelease"]
           /\ UNCHANGED <<dbStatus, killedFlag, executedWhileInactive>>
       ELSE
           \* Proceed to execute next step!
           /\ executedWhileInactive' = (executedWhileInactive \/ (dbStatus # "Running"))
           /\ workerPc' = [workerPc EXCEPT ![w] = "ExecuteStep"]
           /\ UNCHANGED <<dbStatus, killedFlag>>
    /\ UNCHANGED <<stepStatus, lockMap, nextLockGen, lockHolder, pausedFlag,
                   workerOp, workerLock, activeLoops, terminalObserved>>

\* Step 1: Pending step either suspends at a feedback gate (WaitingOnInput)
\* or completes the workflow directly.
RunLoopStepToWait(w) ==
    /\ workerOp[w] = "RunLoop"
    /\ workerPc[w] = "ExecuteStep"
    /\ stepStatus = "Pending"
    /\ stepStatus' = "WaitingOnInput"
    /\ dbStatus'   = "WaitingOnInput"
    /\ terminalObserved' = RecordTerminal("WaitingOnInput")
    \* Current code removes lock from instance_locks for any non-Running status!
    /\ workerPc' = [workerPc EXCEPT ![w] = IF Mode = "current" THEN "CleanupLock" ELSE "ExitRelease"]
    /\ UNCHANGED <<lockMap, nextLockGen, lockHolder, pausedFlag, killedFlag,
                   workerOp, workerLock, activeLoops, executedWhileInactive>>

RunLoopComplete(w) ==
    /\ workerOp[w] = "RunLoop"
    /\ workerPc[w] = "ExecuteStep"
    /\ stepStatus = "Completed"
    /\ dbStatus' = "Completed"
    /\ terminalObserved' = RecordTerminal("Completed")
    /\ killedFlag' = FALSE
    /\ workerPc' = [workerPc EXCEPT ![w] = IF Mode = "current" THEN "CleanupLock" ELSE "ExitRelease"]
    /\ UNCHANGED <<stepStatus, lockMap, nextLockGen, lockHolder, pausedFlag,
                   workerOp, workerLock, activeLoops, executedWhileInactive>>

\* Models `self.instance_locks.write().await.remove(&instance.id)` happening
\* BEFORE `_guard` is dropped at the end of the spawned task!
RunLoopCleanupLock(w) ==
    /\ workerOp[w] = "RunLoop"
    /\ workerPc[w] = "CleanupLock"
    /\ lockMap'  = 0
    /\ workerPc' = [workerPc EXCEPT ![w] = "ExitRelease"]
    /\ UNCHANGED <<dbStatus, stepStatus, nextLockGen, lockHolder, pausedFlag,
                   killedFlag, workerOp, workerLock, activeLoops,
                   terminalObserved, executedWhileInactive>>

RunLoopExitRelease(w) ==
    /\ workerOp[w] = "RunLoop"
    /\ workerPc[w] = "ExitRelease"
    /\ ReleaseMutex(w)
    /\ activeLoops' = activeLoops \ {w}
    /\ workerOp' = [workerOp EXCEPT ![w] = "None"]
    /\ workerPc' = [workerPc EXCEPT ![w] = "Idle"]
    /\ UNCHANGED <<dbStatus, stepStatus, lockMap, nextLockGen, pausedFlag,
                   killedFlag, terminalObserved, executedWhileInactive>>

-----------------------------------------------------------------------------
\* Next-state relation
-----------------------------------------------------------------------------

Next ==
    \E w \in Workers :
        \/ StartPause(w)
        \/ StartKill(w)
        \/ StartResume(w)
        \/ StartRespondGate(w)
        \/ StartRecover(w)
        \/ OpGetLock(w)
        \/ OpAcquireMutex(w)
        \/ PauseCritical(w)
        \/ KillCritical(w)
        \/ ResumeCritical(w)
        \/ RespondGateCritical(w)
        \/ RecoverCritical(w)
        \/ RunLoopEnter(w)
        \/ RunLoopStepToWait(w)
        \/ RunLoopComplete(w)
        \/ RunLoopCleanupLock(w)
        \/ RunLoopExitRelease(w)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Safety invariants
-----------------------------------------------------------------------------

TypeOK ==
    /\ dbStatus \in AllStatuses
    /\ stepStatus \in StepStatuses
    /\ lockMap \in 0..MaxLockGens
    /\ nextLockGen \in 1..(MaxLockGens + 1)
    /\ lockHolder \in [LockIds -> Workers \cup {"None"}]
    /\ pausedFlag \in BOOLEAN
    /\ killedFlag \in BOOLEAN
    /\ activeLoops \subseteq Workers
    /\ terminalObserved \in TerminalStatuses \cup {"None"}
    /\ executedWhileInactive \in BOOLEAN

\* INV-1: Mutual exclusion — at most one worker may execute run_loop for an
\* instance at any instant.
AtMostOneRunLoop ==
    Cardinality(activeLoops) <= 1

\* INV-2: No step execution may proceed once dbStatus is Paused, Waiting, or
\* Terminal.
NoExecutionWhenPausedOrTerminal ==
    ~executedWhileInactive

\* INV-3: Terminal states (Completed, Failed, Killed) are absorbing — once
\* persisted, dbStatus must never be overwritten to a different status.
TerminalStatesAbsorbing ==
    terminalObserved # "None" => dbStatus = terminalObserved

=============================================================================
